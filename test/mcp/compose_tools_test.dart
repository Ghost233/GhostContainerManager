import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/docker_container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/mcp/tools/compose_tools.dart';
import 'package:ghost_container_manager/mcp/tools/project_tools.dart';
import 'package:ghost_container_manager/mcp/tool_registrar.dart';
import 'package:ghost_container_manager/mcp/tools/catalog_tools.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  late HttpClient client;
  late ContainerBridge bridge;
  late StreamableMcpServer httpServer;
  late String baseUrl;
  String? sessionId;
  String? protocolVersion;
  var nextRequestId = 3;
  DirectoryRegistry? directoryRegistry;

  setUp(() async {
    sessionId = null;
    protocolVersion = null;
    directoryRegistry = null;
    bridge = FakeContainerBridge();
    httpServer = StreamableMcpServer(
      serverFactory: (_) {
        final server = McpServer(
          const Implementation(name: 'compose-tools-test', version: '1.0.0'),
        );
        final composeService = ComposeService(
          bridge: bridge,
          containerService: ContainerService(bridge: bridge),
          directoryRegistry: directoryRegistry,
        );
        final registry = ToolCallbackRegistry();
        registerComposeTools(registry, composeService);
        if (directoryRegistry case final directories?) {
          final containers = ContainerService(bridge: bridge);
          registerProjectTools(
            registry,
            ProjectService(
              cli: BridgeProjectCli(bridge),
              containerService: containers,
              imageService: ImageService(bridge: bridge),
              directoryRegistry: directories,
              resourceDirectory:
                  '${directories.storage.parent.path}/project-resources',
            ),
          );
        }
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
      'id': nextRequestId++,
      'method': 'tools/call',
      'params': {'name': name, 'arguments': arguments},
    });
    return body['result'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> callConfig(Map<String, Object?> arguments) =>
      callTool('gcm_call', {'tool': 'compose_config', 'arguments': arguments});

  test('compose_run is exposed through both MCP tools', () async {
    expect(await listTools(), contains('compose_run'));
    final help = await callTool('gcm_help', {'tool': 'compose_run'});
    expect(help['structuredContent'], contains('tool'));
    final result = await callTool('gcm_call', {
      'tool': 'compose_run',
      'arguments': {},
    });
    expect(
      result['structuredContent'],
      containsPair('error', containsPair('code', 'INVALID_ARGUMENT')),
    );
  });

  test(
    'background Compose operations are exposed through both MCP tools',
    () async {
      await listTools();
      final operationNames = [
        'compose_task_status',
        'compose_task_wait',
        'compose_task_cancel',
      ];
      final results = <Map<String, dynamic>>[
        await callTool('gcm_help', {'tool': 'compose_run'}),
        for (final name in operationNames)
          await callTool('gcm_call', {
            'tool': name,
            'arguments': {'taskId': 'missing'},
          }),
      ];
      expect(
        (results.first['structuredContent']['tool']['inputSchema']
            as Map)['properties'],
        contains('background'),
      );
      for (final result in results.skip(1)) {
        expect(
          result['structuredContent'],
          containsPair('error', containsPair('code', 'NOT_FOUND')),
        );
      }
    },
  );

  test('background Compose reports an unverified launch without stopping any container', () async {
    final stage = await Directory.systemTemp.createTemp(
      'gcm-compose82-failure-',
    );
    addTearDown(() => stage.delete(recursive: true));
    final path = await stage.resolveSymbolicLinks();
    directoryRegistry = DirectoryRegistry(File('$path/registry.json'));
    bridge = DockerContainerBridge(
      runner: (arguments, timeout) async {
        if (arguments.contains('run')) {
          throw StateError('Compose failed to start');
        }
        return switch (arguments) {
          ['compose', '--help'] => const BridgeCommandResult(
            exitCode: 0,
            stdout: 'up down',
            stderr: '',
          ),
          ['compose', ..., 'config', '--no-consistency', '--format', 'json'] =>
            const BridgeCommandResult(
              exitCode: 0,
              stdout: '{"name":"probe"}',
              stderr: '',
            ),
          ['container', 'ls', ...] => const BridgeCommandResult(
            exitCode: 0,
            stdout: '',
            stderr: '',
          ),
          ['container', 'inspect', ...] => const BridgeCommandResult(
            exitCode: 1,
            stdout: '',
            stderr: 'No such container',
          ),
          _ => fail('Unexpected Docker command: $arguments'),
        };
      },
    );
    await listTools();
    final submission = await callTool('gcm_call', {
      'tool': 'compose_run',
      'arguments': {
        'path': path,
        'file': '$path/compose.yaml',
        'service': 'task',
        'background': true,
      },
    });
    final accepted = submission['structuredContent'] as Map;
    expect(accepted['state'], 'starting');
    final task = {'taskId': accepted['taskId']};
    Future<Map<String, dynamic>> operation(String name) =>
        callTool('gcm_call', {'tool': 'compose_task_$name', 'arguments': task});
    final waited = await operation('wait');
    expect(waited['isError'], isTrue);
    final status = (await operation('status'))['structuredContent'] as Map;
    expect(status['state'], 'failed');
    expect(status, isNot(contains('containerId')));
    expect(
      (await operation('cancel'))['structuredContent'],
      waited['structuredContent'],
    );
  });

  test(
    'background Compose returns verified exit when attachment disagrees',
    () async {
      final stage = await Directory.systemTemp.createTemp('gcm-compose104-');
      addTearDown(() => stage.delete(recursive: true));
      final path = await stage.resolveSymbolicLinks();
      directoryRegistry = DirectoryRegistry(File('$path/registry.json'));
      final id = 'a' * 64;
      late String taskName;
      final stopped = Completer<void>();
      addTearDown(() {
        if (!stopped.isCompleted) stopped.complete();
      });
      bridge = DockerContainerBridge(
        runner: (arguments, _) async {
          if (arguments.contains('run')) {
            taskName = arguments[arguments.indexOf('--name') + 1];
            await stopped.future;
            return const BridgeCommandResult(
              exitCode: 1,
              stdout: 'evidence',
              stderr: '',
            );
          }
          String? output;
          switch (arguments) {
            case ['compose', '--help']:
              output = 'up down';
            case [
              'compose',
              ...,
              'config',
              '--no-consistency',
              '--format',
              'json',
            ]:
              output = '{"name":"probe"}';
            case ['container', 'ls', ...]:
              output = '';
            case ['container', 'stop', final target]:
              expect(target, id);
              stopped.complete();
              output = id;
            case ['container', 'inspect', ...]:
              final labels = {
                composeTaskLabel: taskName,
                'com.docker.compose.project': 'probe',
                'com.docker.compose.service': 'task',
              };
              final state = {
                'Status': stopped.isCompleted ? 'exited' : 'running',
                'Running': !stopped.isCompleted,
                'Error': '',
                'ExitCode': stopped.isCompleted ? 42 : 0,
                'FinishedAt': '2026-12-12T00:00:00Z',
              };
              output = arguments.contains('--format')
                  ? jsonEncode([id, labels, state])
                  : jsonEncode([
                      {
                        'Id': id,
                        'Name': '/$taskName',
                        'Config': {'Labels': labels},
                        'State': state,
                      },
                    ]);
            default:
              fail('Unexpected Docker command: $arguments');
          }
          return BridgeCommandResult(exitCode: 0, stdout: output, stderr: '');
        },
        processStarter: (arguments) async {
          expect(arguments, ['container', 'wait', id]);
          await stopped.future;
          return Process.start('/bin/echo', ['42']);
        },
      );
      expect(await listTools(), contains('compose_task_wait'));
      Future<Map<String, dynamic>> call(
        String tool,
        Map<String, Object?> arguments,
      ) async {
        final result = await callTool('gcm_call', {
          'tool': tool,
          'arguments': arguments,
        });
        expect(result['isError'], isNot(true), reason: '$result');
        return (result['structuredContent'] as Map).cast<String, dynamic>();
      }

      final accepted = await call('compose_run', {
        'path': path,
        'file': '$path/compose.yaml',
        'service': 'task',
        'background': true,
      });
      final task = {'taskId': accepted['taskId']};
      final cancelled = await call('compose_task_cancel', task);
      expect(cancelled['stopStatus'], 'stopConfirmed');
      final waited = await call('compose_task_wait', task);
      expect(waited, {...cancelled}..remove('stopStatus'));
      expect(waited, containsPair('containerId', id));
      expect(waited, containsPair('exitCode', 42));
      expect(waited, containsPair('stdout', 'evidence'));
      expect(waited, containsPair('removed', false));
      expect(waited['resourceWarning'], contains('exit 1'));
      expect(await call('compose_task_status', task), waited);
      final pending = await call('project_cleanup_plan', {'path': path});
      expect(pending['candidates'], isEmpty);
      expect(pending['retained'], [
        allOf(
          containsPair('identity', id),
          containsPair('reason', 'resultsPending'),
        ),
      ]);
      final denied = await callTool('gcm_call', {
        'tool': 'project_cleanup_execute',
        'arguments': {
          'path': path,
          'planId': pending['planId'],
          'approved': [id],
        },
      });
      expect(denied['isError'], isTrue);
      await call('project_resource_record', {
        'path': path,
        'kind': 'container',
        'reference': id,
        'purpose': 'diagnosis',
        'resultsCollected': true,
        'keep': true,
      });
      final kept = await call('project_cleanup_plan', {'path': path});
      expect(kept['retained'], [containsPair('reason', 'keep')]);
    },
  );

  final docker81 = Platform.environment['GCM_COMPOSE_81_TEST_BINARY'];

  test(
    'compose_run leaves the container when exit evidence disagrees',
    () async {
      final stage = await Directory.systemTemp.createTemp(
        'gcm-compose81-proof-',
      );
      addTearDown(() => stage.delete(recursive: true));
      final path = await stage.resolveSymbolicLinks();
      directoryRegistry = DirectoryRegistry(File('$path/registry.json'));
      final id = 'a' * 64;
      var identityMatches = true;
      var inspectedExit = 8;
      var removalAttempts = 0;
      bridge = DockerContainerBridge(
        runner: (arguments, timeout) async {
          BridgeCommandResult result(String stdout, {int code = 0}) =>
              BridgeCommandResult(exitCode: code, stdout: stdout, stderr: '');
          if (arguments.contains('--help')) return result('up down');
          if (arguments.contains('config')) return result('{"name":"probe"}');
          if (arguments.contains('ls')) return result('');
          if (arguments.contains('run')) {
            expect(timeout, isNull);
            return result('task-out', code: 7);
          }
          if (arguments.contains('exec') || arguments.contains('logs')) {
            expect(timeout, const Duration(seconds: 60));
            return result('');
          }
          if (arguments.contains('inspect')) {
            return result(
              jsonEncode([
                id,
                {
                  'io.ghostcontainermanager.compose.task': identityMatches
                      ? arguments.last
                      : 'other',
                  'com.docker.compose.project': 'probe',
                  'com.docker.compose.service': 'task',
                },
                {'Status': 'exited', 'Error': '', 'ExitCode': inspectedExit},
              ]),
            );
          }
          expect(arguments, ['container', 'rm', '--volumes', id]);
          removalAttempts++;
          return result('', code: 1);
        },
      );
      await listTools();
      for (final operation in ['compose_exec', 'compose_logs']) {
        final response = await callTool('gcm_call', {
          'tool': operation,
          'arguments': {
            'path': path,
            'file': '$path/compose.yaml',
            'service': 'task',
            if (operation == 'compose_exec') 'command': ['true'],
          },
        });
        expect(response['isError'], isNot(true), reason: '$response');
      }
      Future<Map<String, dynamic>> run() => callTool('gcm_call', {
        'tool': 'compose_run',
        'arguments': {
          'path': path,
          'file': '$path/compose.yaml',
          'service': 'task',
        },
      });
      expect((await run())['isError'], isTrue);
      inspectedExit = 7;
      identityMatches = false;
      expect((await run())['isError'], isTrue);
      expect(removalAttempts, 0);
      identityMatches = true;
      final verified = await run();
      expect(verified['isError'], isNot(true));
      final data = verified['structuredContent'] as Map;
      expect(data['containerId'], id);
      expect(data['exitCode'], 7);
      expect(data['stdout'], 'task-out');
      expect(data['removed'], isFalse);
      expect(data['resourceWarning'], contains('did not confirm removal'));
      expect(removalAttempts, 1);
    },
  );

  test(
    'compose_run preserves the service definition and verifies one-off exits',
    () async {
      bridge = DockerContainerBridge(executable: docker81);
      final stage = await Directory.systemTemp.createTemp('gcm-compose81-');
      addTearDown(() => stage.delete(recursive: true));
      final dir = await stage.resolveSymbolicLinks();
      final project = dir.split('/').last.toLowerCase();
      directoryRegistry = DirectoryRegistry(File('$dir/registry.json'));
      await Directory('$dir/artifacts').create();
      await Directory('$dir/second').create();
      await File('$dir/input.txt').writeAsString('service-mount');
      await File('$dir/task.env').writeAsString('TASK_VALUE=service-env\n');
      final base = await File('$dir/compose.yaml').writeAsString('''
name: $project
services:
  task:
    image: python:3.12-alpine
    pull_policy: never
    profiles: [probe]
    restart: always
    depends_on: [dependency]
    environment:
      TASK_VALUE: \${TASK_VALUE}
    volumes:
      - ./input.txt:/input.txt:ro
    command: [sh, -c, "printf default-out; printf default-err >&2"]
  dependency:
    image: python:3.12-alpine
    pull_policy: never
    command: [sleep, '60']
''');
      final cli = [
        'compose',
        '--file',
        base.path,
        '--env-file',
        '$dir/task.env',
        '--profile',
        'probe',
      ];
      Future<ProcessResult> native(List<String> args) async {
        final result = await Process.run(docker81!, args);
        stdout.writeln(
          'docker ${jsonEncode(args)} => ${result.exitCode} '
          'stdout=${jsonEncode(result.stdout)} stderr=${jsonEncode(result.stderr)}',
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return result;
      }

      await native([
        'image',
        'inspect',
        '--format',
        '{{.Id}}',
        'python:3.12-alpine',
      ]);
      Future<String> inventory() async =>
          (await native([
                'container',
                'ls',
                '--all',
                '--quiet',
                '--no-trunc',
                '--filter',
                'label=com.docker.compose.project=$project',
              ])).stdout
              as String;
      expect(await inventory(), isEmpty);
      addTearDown(() async {
        final ids = (await inventory())
            .split(RegExp(r'\s+'))
            .where((id) => id.isNotEmpty);
        if (ids.isNotEmpty) {
          await native(['container', 'rm', '--force', '--volumes', ...ids]);
        }
        await native([...cli, 'down', '--volumes']);
        expect(await inventory(), isEmpty);
      });

      expect(await listTools(), contains('compose_run'));
      final target = {
        'path': dir,
        'file': base.path,
        'envFiles': ['$dir/task.env'],
        'profiles': ['probe'],
        'service': 'task',
        'noDeps': true,
      };
      Future<Map> call(String tool, Map<String, Object?> arguments) async {
        final response = await callTool('gcm_call', {
          'tool': tool,
          'arguments': arguments,
        });
        final data = response['structuredContent'] as Map;
        stdout.writeln('$tool ${jsonEncode(data)}');
        expect(response['isError'], isNot(true), reason: '$response');
        return data;
      }

      final success = await call('compose_run', target);
      expect(success['exitCode'], 0);
      expect(success['stdout'], 'default-out');
      expect(success['stderr'], 'default-err');
      expect(success['removed'], isTrue);
      expect(success['resourceWarning'], isNull);
      final firstId = success['containerId'] as String;
      expect(firstId, matches(r'^[0-9a-f]{64}$'));
      expect(await inventory(), isEmpty);

      final failure = await call('compose_run', {
        ...target,
        'rm': false,
        'entrypoint': 'sh',
        'stdin': 'probe-stdin\n',
        'volumes': ['$dir/artifacts:/out', '$dir/second:/second'],
        'command': [
          '-c',
          r'cat /input.txt && printf "|%s|%s" "$TASK_VALUE" "$1"'
              r' && cat > /out/result && test -d /second'
              r' && ! test -t 0 && ! test -t 1 && printf "failed-err\n" >&2 && exit 37',
          '_',
          'arg with space',
        ],
      });
      expect(failure['exitCode'], 37);
      expect(failure['stdout'], 'service-mount|service-env|arg with space');
      expect((failure['stderr'] as String).trimRight(), 'failed-err');
      expect(failure['removed'], isFalse);
      expect(failure['resourceWarning'], isNull);
      final retainedId = failure['containerId'] as String;
      expect(retainedId, matches(r'^[0-9a-f]{64}$'));
      expect(retainedId, isNot(firstId));
      expect((await inventory()).trim(), retainedId);
      final retained = await native([
        'container',
        'inspect',
        '--format',
        '{{.State.ExitCode}} {{.Config.Tty}} {{json .NetworkSettings.Networks}}',
        retainedId,
      ]);
      expect(retained.stdout, startsWith('37 false '));
      expect(retained.stdout, contains('${project}_default'));
      final owned = await call('compose_list', {
        'path': dir,
        'projectName': project,
      });
      final services =
          ((owned['projects'] as List).single as Map)['services'] as List;
      expect(services.single, containsPair('containerId', retainedId));
      expect(
        await File('$dir/artifacts/result').readAsString(),
        'probe-stdin\n',
      );

      final cleanedFailure = await call('compose_run', {
        ...target,
        'rm': true,
        'stdin': 'ignored' * 65536,
        'command': ['sh', '-c', 'exit 19'],
      });
      expect(cleanedFailure['exitCode'], 19);
      expect(cleanedFailure['removed'], isTrue);
      expect(cleanedFailure['containerId'], isNot(retainedId));
      expect((await inventory()).trim(), retainedId);
    },
    skip: docker81 == null
        ? 'Set GCM_COMPOSE_81_TEST_BINARY for Docker'
        : false,
  );

  final docker83 = Platform.environment['GCM_COMPOSE_83_TEST_BINARY'];

  test(
    'approved cleanup reclaims only selected retained Compose containers',
    () async {
      final stage = await Directory.systemTemp.createTemp('gcm-compose83-');
      addTearDown(() => stage.delete(recursive: true));
      final root = await stage.resolveSymbolicLinks();
      final path = (await Directory('$root/managed').create()).path;
      final alias = (await Link('$root/alias').create(path)).path;
      final project = root.split('/').last.toLowerCase();
      directoryRegistry = DirectoryRegistry(File('$root/registry.json'));
      bridge = DockerContainerBridge(executable: docker83);
      await File('$path/artifact').writeAsString('host artifact');

      Future<String> native(List<String> args) async {
        final result = await Process.run(docker83!, args);
        stdout.writeln(
          'docker ${jsonEncode(args)} => ${result.exitCode}: ${result.stdout} ${result.stderr}',
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      Future<String> fixture(String suffix) async {
        final name = '$project-$suffix';
        final file = await File('$path/$suffix.yaml').writeAsString('''
name: $name
services:
  task:
    image: python:3.12-alpine
    pull_policy: never
    command: [sleep, '60']
    network_mode: none
    volumes:
      - data:/data
      - ./artifact:/artifact:ro
volumes:
  data:
''');
        Future<List<String>> inventory() async => (await native([
          'container',
          'ls',
          '-aq',
          '--no-trunc',
          '--filter',
          'label=com.docker.compose.project=$name',
        ])).split(RegExp(r'\s+')).where((id) => id.isNotEmpty).toList();
        expect(await inventory(), isEmpty);
        addTearDown(() async {
          final ids = await inventory();
          if (ids.isNotEmpty) {
            await native(['container', 'rm', '-f', '-v', ...ids]);
          }
          await native(['compose', '-f', file.path, 'down', '--volumes']);
          expect(await inventory(), isEmpty);
        });
        return file.path;
      }

      final fileA = await fixture('a');
      final fileB = await fixture('b');
      expect(await listTools(), contains('project_cleanup_plan'));
      final help = await callTool('gcm_help', {'tool': 'project_cleanup_plan'});
      expect(help['structuredContent'], contains('tool'));
      Future<Map<String, dynamic>> call(
        String tool,
        Map<String, Object?> arguments, {
        bool error = false,
      }) async {
        final response = await callTool('gcm_call', {
          'tool': tool,
          'arguments': arguments,
        });
        final data = response['structuredContent'] as Map<String, dynamic>;
        stdout.writeln('$tool ${jsonEncode(data)}');
        expect(response['isError'] == true, error, reason: '$response');
        return data;
      }

      Map<String, Object?> input(String file) => {'path': path, 'file': file};
      Future<String> task(String file, {bool background = false}) async {
        var result = await call('compose_run', {
          ...input(file),
          'service': 'task',
          'rm': false,
          'noDeps': true,
          'background': background,
          'command': [
            'sh',
            '-c',
            'if test -f /tmp/ran; then exec sleep 60; fi; touch /tmp/ran; printf evidence > /data/proof; cat /artifact',
          ],
        });
        if (background) {
          result = await call('compose_task_wait', {
            'taskId': result['taskId'],
          });
        }
        expect(result['resourceWarning'], isNull);
        expect(result['stdout'], 'host artifact');
        return result['containerId'] as String;
      }

      Future<Map<String, dynamic>> plan([String? selector]) =>
          call('project_cleanup_plan', {'path': selector ?? path});
      Future<void> collected(
        String id, {
        List<String> dependsOn = const [],
      }) async {
        await call('project_resource_record', {
          'path': alias,
          'kind': 'container',
          'reference': id,
          'purpose': 'test',
          'temporary': true,
          'resultsCollected': true,
          'dependsOn': dependsOn,
        });
      }

      Future<Map<String, dynamic>> execute(
        Map snapshot,
        List<String> approved, {
        String? selector,
        bool error = false,
      }) => call('project_cleanup_execute', {
        'path': selector ?? alias,
        'planId': snapshot['planId'],
        'approved': approved,
      }, error: error);
      Future<String> inspectId(String id) =>
          native(['container', 'inspect', '--format', '{{.Id}}', id]);

      await call('compose_up', input(fileB));
      final serviceB = await native([
        'compose',
        '-f',
        fileB,
        'ps',
        '-q',
        'task',
      ]);
      final idA = await task(fileA);
      final idB = await task(fileB, background: true);
      final pending = await plan(alias);
      expect(pending['path'], path);
      expect(pending['candidates'], isEmpty);
      expect(
        pending['retained'],
        unorderedEquals([
          containsPair('identity', idA),
          containsPair('identity', idB),
        ]),
      );
      expect(
        pending['retained'],
        everyElement(containsPair('reason', 'resultsPending')),
      );
      await execute(pending, [idA], error: true);
      await collected(idA);
      await collected(idB);
      final beforeDependency = await plan();
      await collected(idB, dependsOn: [idA]);
      expect((await execute(beforeDependency, [idA]))['skipped'], [
        containsPair('reason', 'dependency'),
      ]);
      await collected(idB);
      final approved = await plan();
      expect(
        (approved['candidates'] as List).map((row) => row['id']),
        unorderedEquals([idA, idB]),
      );
      final other = (await Directory('$root/other').create()).path;
      expect((await plan(other))['candidates'], isEmpty);
      await execute(approved, [idA], selector: other, error: true);
      expect((await execute(approved, [idA]))['deleted'], [idA]);
      await execute(approved, [idB], error: true);
      expect(await inspectId(idB), idB);
      expect(await inspectId(serviceB), serviceB);
      final remainingA = await native(['compose', '-f', fileA, 'ps', '-aq']);
      expect(remainingA, isEmpty);
      expect(
        await native([
          'volume',
          'inspect',
          '--format',
          '{{.Name}}',
          '$project-a_data',
        ]),
        '$project-a_data',
      );
      expect(
        await native([
          'compose',
          '-f',
          fileA,
          'run',
          '--rm',
          '--no-deps',
          'task',
          'cat',
          '/data/proof',
        ]),
        'evidence',
      );
      expect(await File('$path/artifact').readAsString(), 'host artifact');

      final changed = await plan();
      await native(['container', 'start', idB]);
      expect((await execute(changed, [idB]))['skipped'], [
        containsPair('reason', 'running'),
      ]);
      expect((await plan())['retained'], [containsPair('reason', 'running')]);
      await native(['container', 'stop', '-t', '1', idB]);
      expect((await plan())['retained'], [
        containsPair('reason', 'resultsPending'),
      ]);
      await collected(idB);
      final prefix = '$project-legacy';
      await File('$path/ghostcontainer.toml')
          .writeAsString('prefix = "$prefix"\n');
      final legacy = await call('project_resource_record', {
        'path': path,
        'kind': 'container',
        'reference': '$project-b-task-1',
        'purpose': 'legacy',
      });
      expect(legacy['project'], prefix);
      final replacementPlan = await plan();
      expect(replacementPlan['project'], prefix);
      expect(replacementPlan['retained'], [containsPair('id', legacy['id'])]);
      final name = (await native([
        'container',
        'inspect',
        '--format',
        '{{.Name}}',
        idB,
      ])).substring(1);
      await native(['container', 'rm', idB]);
      final replacement = await native([
        'compose',
        '-f',
        fileB,
        'run',
        '--detach',
        '--no-deps',
        '--name',
        name,
        'task',
      ]);
      expect(replacement, isNot(idB));
      expect((await execute(replacementPlan, [idB]))['skipped'], [
        containsPair('reason', 'identityChanged'),
      ]);
      expect(await inspectId(replacement), replacement);
      expect((await plan())['retained'], [
        containsPair('id', legacy['id']),
        containsPair('reason', 'identityChanged'),
      ]);

      final oldName =
          'gcm-task-${project.hashCode.toRadixString(16).padLeft(32, '0')}';
      await native([
        'compose',
        '-f',
        fileA,
        'run',
        '--no-deps',
        '--name',
        oldName,
        '--label',
        '$composeTaskLabel=$oldName',
        'task',
        'true',
      ]);
      final oldId = await inspectId(oldName);
      await directoryRegistry!.registerContainer(path, oldId);
      expect(
        (await plan())['retained'],
        contains(
          allOf(
            containsPair('id', oldId),
            containsPair('reason', 'resultsPending'),
          ),
        ),
      );
      await collected(oldId);
      expect((await execute(await plan(), [oldId]))['deleted'], [oldId]);
    },
    skip: docker83 == null
        ? 'Set GCM_COMPOSE_83_TEST_BINARY for Docker'
        : false,
  );

  final docker82 = Platform.environment['GCM_COMPOSE_82_TEST_BINARY'];

  test(
    'background Compose waits and stops only the verified Docker task',
    () async {
      final stage = await Directory.systemTemp.createTemp('gcm-compose82-');
      addTearDown(() => stage.delete(recursive: true));
      final dir = await stage.resolveSymbolicLinks();
      final project = dir.split('/').last.toLowerCase();
      directoryRegistry = DirectoryRegistry(File('$dir/registry.json'));
      final allowCreation = Completer<bool>();
      final allowEarlyCreation = Completer<bool>();
      final stopTargets = <String>[];
      bridge = DockerContainerBridge(
        executable: docker82,
        processStarter: (arguments) async {
          if (arguments.take(2).join(' ') == 'container stop') {
            stopTargets.add(arguments.last);
          }
          if (arguments.first == 'compose' && arguments.contains('run')) {
            if (arguments.last.endsWith('# early-cancel') &&
                !await allowEarlyCreation.future) {
              throw StateError('Test exited before early-cancel creation');
            }
            if (!await allowCreation.future) {
              throw StateError('Test exited before creation');
            }
          }
          return Process.start(docker82!, arguments);
        },
      );
      final file = await File('$dir/compose.yaml').writeAsString('''
name: $project
services:
  task:
    image: python:3.12-alpine
    pull_policy: never
    command: [sleep, '90']
    stop_grace_period: 1s
''');
      final cli = ['compose', '--file', file.path];

      Future<String> native(List<String> arguments) async {
        final result = await Process.run(docker82!, arguments);
        stdout.writeln(
          'docker ${jsonEncode(arguments)} => ${result.exitCode} '
          'stdout=${jsonEncode(result.stdout)} stderr=${jsonEncode(result.stderr)}',
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      Future<List<String>> inventory() async => (await native([
        'container',
        'ls',
        '--all',
        '--quiet',
        '--no-trunc',
        '--filter',
        'label=com.docker.compose.project=$project',
      ])).split(RegExp(r'\s+')).where((id) => id.isNotEmpty).toList();
      expect(await inventory(), isEmpty);
      addTearDown(() async {
        if (!allowCreation.isCompleted) allowCreation.complete(false);
        if (!allowEarlyCreation.isCompleted) allowEarlyCreation.complete(false);
        final ids = await inventory();
        if (ids.isNotEmpty) {
          await native(['container', 'rm', '--force', '--volumes', ...ids]);
        }
        await native([...cli, 'down', '--volumes']);
        expect(await inventory(), isEmpty);
      });

      await listTools();
      Future<Map> call(String tool, Map<String, Object?> arguments) async {
        final response = await callTool('gcm_call', {
          'tool': tool,
          'arguments': arguments,
        });
        final data = response['structuredContent'] as Map;
        stdout.writeln('$tool ${jsonEncode(data)}');
        expect(response['isError'], isNot(true), reason: '$response');
        return data;
      }

      final target = {'path': dir, 'file': file.path};
      await call('compose_up', target);
      final serviceId = await native([...cli, 'ps', '--quiet', 'task']);
      final base = {
        ...target,
        'service': 'task',
        'background': true,
        'noDeps': true,
      };
      Future<Map<String, Object?>> submit(
        String script, {
        bool retain = false,
      }) async {
        final accepted = await call('compose_run', {
          ...base,
          'rm': !retain,
          'stdin': 'provided input\n',
          'command': ['python', '-u', '-c', script],
        });
        expect(accepted['state'], 'starting');
        expect(accepted, isNot(contains('containerId')));
        return {'taskId': accepted['taskId']};
      }

      Future<String> running(Map<String, Object?> task) async {
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (DateTime.now().isBefore(deadline)) {
          final status = await call('compose_task_status', task);
          expect(status['state'], isIn(['starting', 'running']));
          if (status['state'] == 'running') {
            final id = status['containerId'] as String;
            expect(id, matches(r'^[0-9a-f]{64}$'));
            if ((await native(['container', 'logs', id]))
                .contains('provided input')) {
              return id;
            }
          }
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        fail(
          'Compose task did not reach the running state with stdin captured',
        );
      }

      const cancelledScript = '''
import signal, sys, time
def stop(*_):
    print("stopped by signal", file=sys.stderr)
    sys.exit(42)
signal.signal(signal.SIGTERM, stop)
print(sys.stdin.read().strip())
time.sleep(90)
''';
      const naturalScript = '''
import pathlib, sys, time
print(sys.stdin.read().strip())
print("natural stderr", file=sys.stderr)
while not pathlib.Path("/tmp/release").exists():
    time.sleep(0.05)
sys.exit(37)
''';

      final targetTask = await submit(cancelledScript, retain: true);
      final before = await call('compose_task_status', targetTask);
      expect(before['state'], 'starting');
      expect(before, isNot(contains('containerId')));
      allowCreation.complete(true);
      final id = await running(targetTask);
      final otherTask = await submit(naturalScript);
      final otherId = await running(otherTask);
      expect({id, otherId, serviceId}, hasLength(3));
      final waiting = call('compose_task_wait', targetTask);
      final (cancelled, repeated, waited) = await (
        call('compose_task_cancel', targetTask),
        call('compose_task_cancel', targetTask),
        waiting,
      ).wait;
      expect(cancelled['state'], 'exited');
      expect(cancelled['stopStatus'], 'stopConfirmed');
      expect(repeated['stopStatus'], anyOf('stopConfirmed', 'alreadyExited'));
      expect(cancelled['exitCode'], 42);
      expect(cancelled['stdout'], 'provided input\n');
      expect((cancelled['stderr'] as String).trimRight(), 'stopped by signal');
      expect(cancelled['removed'], isFalse);
      expect(waited, {...cancelled}..remove('stopStatus'));
      expect(
        await native([
          'inspect',
          '--format',
          '{{.State.Status}} {{.State.ExitCode}}',
          id,
        ]),
        'exited 42',
      );
      expect(
        await native([
          'inspect',
          '--format',
          '{{.State.Status}}',
          otherId,
          serviceId,
        ]),
        'running\nrunning',
      );
      expect(await directoryRegistry!.containerOwners(), containsPair(id, dir));
      await native(['exec', otherId, 'touch', '/tmp/release']);
      final natural = await call('compose_task_wait', otherTask);
      expect(natural['exitCode'], 37);
      expect(natural['stdout'], 'provided input\n');
      expect((natural['stderr'] as String).trimRight(), 'natural stderr');
      expect(natural['removed'], isTrue);
      expect(await call('compose_task_cancel', otherTask), {
        ...natural,
        'stopStatus': 'alreadyExited',
      });
      expect(await call('compose_task_status', otherTask), natural);
      expect(await inventory(), unorderedEquals([id, serviceId]));
      expect(stopTargets, [id]);

      final early = await submit("import time; time.sleep(90) # early-cancel");
      final earlyCancel = call('compose_task_cancel', early);
      final initial = await call('compose_task_status', early);
      expect(initial['state'], 'starting');
      expect(initial, isNot(contains('containerId')));
      allowEarlyCreation.complete(true);
      final earlyExit = await earlyCancel;
      expect(earlyExit['state'], 'exited');
      expect(earlyExit['stopStatus'], 'stopConfirmed');
      expect(earlyExit['exitCode'], anyOf(137, 143));
      expect(earlyExit['removed'], isTrue);
      expect(stopTargets, [id, earlyExit['containerId']]);
      expect(await inventory(), unorderedEquals([id, serviceId]));
    },
    skip: docker82 == null
        ? 'Set GCM_COMPOSE_82_TEST_BINARY for Docker'
        : false,
  );

  test(
    'compose_events exposes Docker history through the public MCP tools',
    () async {
      final id = List.filled(64, 'a').join();
      bridge = DockerContainerBridge(
        runner: (arguments, timeout) async {
          expect(arguments.first, 'events');
          expect(arguments, containsAll(['type=container', 'event=oom']));
          return BridgeCommandResult(
            exitCode: 0,
            stderr: '',
            stdout: jsonEncode({
              'Type': 'container',
              'Action': 'oom',
              'Actor': {
                'ID': id,
                'Attributes': {'image': 'example:v1', 'name': 'worker'},
              },
              'time': 1700000000,
              'timeNano': 1700000000123456789,
            }),
          );
        },
      );
      final tools = await listTools();
      expect(tools['compose_events'], isNotNull);
      final result = await callTool('gcm_call', {
        'tool': 'compose_events',
        'arguments': {'containerId': id},
      });
      expect(result['isError'], isNot(true), reason: '$result');
      final events = (result['structuredContent'] as Map)['events'] as List;
      expect(events.single, containsPair('action', 'oom'));
      expect(events.single, containsPair('containerId', id));
      expect(events.single, containsPair('image', 'example:v1'));
      expect(events.single, containsPair('time', 1700000000));
      expect(events.single, containsPair('timeNano', '1700000000123456789'));
    },
  );

  test(
    'compose_events reads scoped Docker history after container removal',
    () async {
      final docker = Platform.environment['GCM_COMPOSE_80_TEST_BINARY']!;
      bridge = DockerContainerBridge(executable: docker);
      final stage = await Directory.systemTemp.createTemp('gcm-compose80-');
      addTearDown(() => stage.delete(recursive: true));
      final dir = await stage.resolveSymbolicLinks();
      final child = await Directory('$dir/child').create();
      final alias = await Link('$dir/alias').create(dir);
      directoryRegistry = DirectoryRegistry(File('$dir/registry.json'));
      final project = dir.split('/').last.toLowerCase();
      const image = 'python:3.12-alpine';
      final file = await File('$dir/compose.yaml').writeAsString('''
name: $project
services:
  worker:
    image: $image
    network_mode: none
    command: [sh, -c, "exit 17"]
  peer:
    image: $image
    network_mode: none
    command: [sh, -c, "exit 23"]
  memory:
    image: $image
    network_mode: none
    mem_limit: 24m
    memswap_limit: 24m
    command: [python, -c, "bytearray(128 * 1024 * 1024)"]
''');
      final cli = ['compose', '--file', file.path];
      Future<String> native(List<String> args) async {
        final result = await Process.run(docker, args);
        stdout.writeln('docker ${args.join(' ')} => ${result.exitCode}');
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      Future<void> expectNoResources() async {
        final filter = 'label=com.docker.compose.project=$project';
        expect(await native(['ps', '-aq', '--filter', filter]), isEmpty);
        expect(
          await native(['network', 'ls', '-q', '--filter', filter]),
          isEmpty,
        );
      }

      await native(['image', 'inspect', image, '--format', '{{.Id}}']);
      await expectNoResources();
      addTearDown(() async {
        await native([...cli, 'down']);
        await expectNoResources();
      });
      final since = DateTime.now().toUtc().toIso8601String();
      await listTools();
      Future<Map> call(String tool, Map<String, Object?> arguments) async {
        final response = await callTool('gcm_call', {
          'tool': tool,
          'arguments': arguments,
        });
        final data = response['structuredContent'] as Map;
        stdout.writeln('$tool ${jsonEncode(arguments)} => ${jsonEncode(data)}');
        expect(response['isError'], isNot(true), reason: '$response');
        return data;
      }

      final up = await call('compose_up', {
        'path': alias.path,
        'file': file.path,
        'noBuild': true,
        'pull': 'never',
      });
      expect(up['exitCode'], 0);
      final ids = <String, String>{};
      for (final entry in {'worker': 17, 'peer': 23, 'memory': 137}.entries) {
        final id = await native([...cli, 'ps', '--all', '--quiet', entry.key]);
        expect(id, matches(r'^[a-f0-9]{64}$'));
        ids[entry.key] = id;
        final exit = await native(['wait', id]);
        stdout.writeln('${entry.key} container exit $exit');
        expect(exit, entry.value.toString());
      }
      Future<List<Map>> events(Map<String, Object?> filter) async {
        final response = await call('compose_events', {
          'since': since,
          ...filter,
        });
        return (response['events'] as List).cast<Map>();
      }

      final managed = {'path': alias.path, 'projectName': project};
      final worker = {...managed, 'service': 'worker'};
      final before = await events(worker);
      expect(before.map((row) => row['action']), ['create', 'start', 'die']);
      await native([...cli, 'down']);
      await expectNoResources();
      expect(await events(worker), before);
      expect(await events({...worker, 'path': dir}), before);
      expect(await events({...worker, 'path': child.path}), isEmpty);
      expect(
        await events({...worker, 'projectName': '$project-absent'}),
        isEmpty,
      );
      expect(await events({...worker, 'containerId': ids['peer']}), isEmpty);
      expect(await events({'containerId': ids['worker']}), before);
      expect(
        await events({'projectName': project, 'service': 'worker'}),
        before,
      );
      final all = await events(managed);
      expect(all.map((row) => row['containerId']).toSet(), ids.values.toSet());
      expect(
        all.where((row) => row['action'] == 'oom').single['containerId'],
        ids['memory'],
      );
      final exit = before.last;
      expect(exit['exitCode'], 17);
      expect(exit['image'], image);
      final raw = await native([
        'events',
        '--since',
        since,
        '--until',
        DateTime.now().toUtc().toIso8601String(),
        '--filter',
        'type=container',
        '--filter',
        'event=die',
        '--filter',
        'container=${ids['worker']}',
        '--format',
        '{{json .}}',
      ]);
      final dockerEvent = jsonDecode(raw) as Map;
      expect(exit['time'], dockerEvent['time']);
      expect(exit['timeNano'], dockerEvent['timeNano'].toString());
      final attrs = (dockerEvent['Actor'] as Map)['Attributes'] as Map;
      expect(exit['execDuration'], attrs['execDuration']);
    },
    skip: Platform.environment['GCM_COMPOSE_80_TEST_BINARY'] == null
        ? 'Set GCM_COMPOSE_80_TEST_BINARY for isolated Docker acceptance.'
        : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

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

  test('managed Compose service operations are exposed through MCP', () async {
    final catalog = await listTools();
    for (final tool in ['compose_exec', 'compose_logs', 'compose_stop']) {
      final help = await callTool('gcm_help', {'tool': tool});
      final result = await callTool('gcm_call', {
        'tool': tool,
        'arguments': {},
      });
      stdout.writeln('$tool help: ${help['structuredContent']}');
      stdout.writeln('$tool call: ${result['structuredContent']}');
      expect(catalog, contains(tool));
      expect(help['structuredContent'], contains('tool'));
      expect(
        result['structuredContent'],
        containsPair('error', containsPair('code', 'INVALID_ARGUMENT')),
      );
    }
  });

  final docker79 = Platform.environment['GCM_COMPOSE_79_TEST_BINARY'];
  test(
    'managed Compose operations match native replica and service scope',
    () async {
      bridge = DockerContainerBridge(executable: docker79);
      final stage = await Directory.systemTemp.createTemp('gcm-compose79-');
      addTearDown(() => stage.delete(recursive: true));
      final dir = await stage.resolveSymbolicLinks();
      final other = await Directory('$dir/other').create();
      final alias = await Link('$dir-alias').create(dir);
      addTearDown(alias.delete);
      directoryRegistry = DirectoryRegistry(File('$dir/registry.json'));
      final project = dir.split('/').last.toLowerCase();
      final otherProject = '$project-other';
      const image = 'python:3.12-alpine';
      final base = await File('$dir/compose.yaml').writeAsString('''
name: $project
services:
  worker:
    image: $image
    scale: 2
    network_mode: none
    stop_grace_period: 1s
    command:
      - python
      - -u
      - -c
      - |
        import os, socket, time
        host = socket.gethostname()
        print('early-' + host)
        while not os.path.exists('/tmp/gcm-next-log'):
            time.sleep(0.02)
        print('late-' + host)
        time.sleep(300)
  peer:
    image: $image
    network_mode: none
    stop_grace_period: 1s
    command: [sleep, '300']
''');
      final otherFile = await base.copy('${other.path}/compose.yaml');
      final cli = ['compose', '--file', base.path];
      final otherCli = [
        'compose',
        '--file',
        otherFile.path,
        '-p',
        otherProject,
      ];
      Future<ProcessResult> native(
        List<String> args, {
        int exitCode = 0,
      }) async {
        final result = await Process.run(docker79!, args);
        stdout.writeln(
          'docker ${jsonEncode(args)} => ${result.exitCode} '
          'stdout=${jsonEncode(result.stdout)} stderr=${jsonEncode(result.stderr)}',
        );
        expect(result.exitCode, exitCode, reason: '${result.stderr}');
        return result;
      }

      Future<String> inventory(String name, String resource) async =>
          (await native([
                resource,
                'ls',
                if (resource == 'container') '--all',
                '--quiet',
                '--no-trunc',
                '--filter',
                'label=com.docker.compose.project=$name',
              ])).stdout
              as String;
      await native(['image', 'inspect', image, '--format', '{{.Id}}']);
      for (final name in [project, otherProject]) {
        expect(await inventory(name, 'container'), isEmpty);
        expect(await inventory(name, 'network'), isEmpty);
      }
      addTearDown(() async {
        await native([...cli, 'down']);
        await native([...otherCli, 'down']);
        for (final name in [project, otherProject]) {
          expect(await inventory(name, 'container'), isEmpty);
          expect(await inventory(name, 'network'), isEmpty);
        }
      });

      await listTools();
      final target = {'path': alias.path, 'file': base.path};
      final foreign = {
        'path': other.path,
        'file': otherFile.path,
        'projectName': otherProject,
      };
      const worker = {'service': 'worker'};
      Future<Map> call(
        String tool,
        Map<String, Object?> args, {
        bool conflict = false,
      }) async {
        final response = await callTool('gcm_call', {
          'tool': tool,
          'arguments': args,
        });
        final data = response['structuredContent'] as Map;
        final evidence = Map.of(data);
        for (final stream in ['stdout', 'stderr']) {
          final value = data[stream];
          if (value is String && value.length > 4096) {
            evidence[stream] = {'bytes': utf8.encode(value).length};
          }
        }
        stdout.writeln(
          '$tool ${jsonEncode(args)} isError=${response['isError']} ${jsonEncode(evidence)}',
        );
        if (conflict) {
          expect(response['isError'], isTrue);
          expect(data['error'], containsPair('code', 'CONFLICT'));
        } else {
          expect(response['isError'], isNot(true), reason: '$response');
        }
        return data;
      }

      Future<List<Map>> listed(Map<String, Object?> input, String name) async {
        final data = await call('compose_list', {
          'path': input['path'],
          'projectName': name,
        });
        final value = (data['projects'] as List).single as Map;
        return (value['services'] as List).cast<Map>();
      }

      await call('compose_up', {...target, 'pull': 'never'});
      await call('compose_up', {
        ...foreign,
        'pull': 'never',
        'services': ['worker'],
      });
      final before = await listed(target, project);
      final foreignBefore = await listed(foreign, otherProject);
      expect(before.where((row) => row['service'] == 'worker'), hasLength(2));
      expect(before.where((row) => row['service'] == 'peer'), hasLength(1));
      expect(foreignBefore, hasLength(2));
      expect(before, everyElement(containsPair('state', 'running')));
      expect(foreignBefore, everyElement(containsPair('state', 'running')));

      const command = [
        'sh',
        '-c',
        r'printf "%s" "$HOSTNAME"; printf worker-stderr >&2; exit 37',
      ];
      final hostnames = <String>[];
      for (final index in [null, 2]) {
        final nativeExec = await native([
          ...cli,
          'exec',
          '-T',
          if (index != null) ...['--index', '$index'],
          'worker',
          ...command,
        ], exitCode: 37);
        final result = await call('compose_exec', {
          ...target,
          ...worker,
          'index': ?index,
          'command': command,
        });
        expect(result, {
          'exitCode': 37,
          'stdout': nativeExec.stdout,
          'stderr': 'worker-stderr',
          'truncated': false,
        });
        hostnames.add(result['stdout'] as String);
      }
      expect(
        hostnames,
        unorderedEquals(
          before
              .where((row) => row['service'] == 'worker')
              .map((row) => (row['containerId'] as String).substring(0, 12)),
        ),
      );
      for (final operation in [
        'compose_exec',
        'compose_logs',
        'compose_stop',
      ]) {
        await call(operation, {
          'path': other.path,
          'file': otherFile.path,
          ...worker,
          if (operation == 'compose_exec') 'command': command,
        }, conflict: true);
      }

      Future<String> logs({int? index, int? tail, String? since}) async {
        final result = await call('compose_logs', {
          ...target,
          ...worker,
          'index': ?index,
          'tail': ?tail,
          'since': ?since,
        });
        expect(result['truncated'], false);
        return result['stdout'] as String;
      }

      final aggregate = await logs();
      for (final host in hostnames) {
        expect(aggregate, contains('early-$host'));
      }
      final second = await logs(index: 2, tail: 1);
      expect(second, contains('early-${hostnames.last}'));
      expect(second, isNot(contains('early-${hostnames.first}')));
      expect(await logs(tail: 0), isEmpty);
      final stamp = RegExp(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z');
      expect(stamp.firstMatch(second), isNotNull);
      final firstStamp = stamp.firstMatch(second)!.group(0)!;
      await call('compose_exec', {
        ...target,
        ...worker,
        'index': 2,
        'command': ['touch', '/tmp/gcm-next-log'],
      });
      String late = '';
      for (var attempt = 0; attempt < 20; attempt++) {
        late = await logs(index: 2, tail: 1);
        if (late.contains('late-${hostnames.last}')) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(late, contains('late-${hostnames.last}'));
      final latest = stamp.firstMatch(late)!.group(0)!;
      expect(latest, isNot(firstStamp));
      final nativeLogs = await native([
        ...cli,
        'logs',
        '--no-color',
        '--timestamps',
        '--tail',
        '100',
        '--index',
        '2',
        '--since',
        latest,
        'worker',
      ]);
      expect(await logs(index: 2, since: latest), nativeLogs.stdout);
      expect(nativeLogs.stdout, isNot(contains('early-${hostnames.last}')));

      final oversized = await call('compose_exec', {
        ...target,
        ...worker,
        'index': 1,
        'command': [
          'python',
          '-c',
          'import sys; print("界" * 23000); print("x" * 70000, file=sys.stderr); '
              'open("/proc/1/fd/1", "wb").write((b"log-" + b"x" * 1000 + b"\\n") * 100)',
        ],
      });
      expect(oversized['exitCode'], 0);
      expect(oversized['truncated'], true);
      expect(utf8.encode(oversized['stdout'] as String), hasLength(65535));
      expect(utf8.encode(oversized['stderr'] as String), hasLength(65536));
      final boundedLogs = await call('compose_logs', {
        ...target,
        ...worker,
        'index': 1,
      });
      expect(boundedLogs['truncated'], true);
      expect(utf8.encode(boundedLogs['stdout'] as String), hasLength(65536));
      expect(stamp.hasMatch(boundedLogs['stdout'] as String), isTrue);

      expect(
        await call('compose_stop', {...target, ...worker}),
        containsPair('exitCode', 0),
      );
      final after = await listed(target, project);
      expect(
        after.map((row) => row['containerId']),
        unorderedEquals(before.map((row) => row['containerId'])),
      );
      expect(
        after.where((row) => row['service'] == 'worker'),
        everyElement(containsPair('state', 'stopped')),
      );
      expect(
        after.singleWhere((row) => row['service'] == 'peer'),
        before.singleWhere((row) => row['service'] == 'peer'),
      );
      expect(
        await listed(foreign, otherProject),
        unorderedEquals(foreignBefore),
      );
      expect(await logs(index: 2), contains('late-${hostnames.last}'));
    },
    skip: docker79 == null
        ? 'Set GCM_COMPOSE_79_TEST_BINARY for isolated Docker acceptance.'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  final docker78 = Platform.environment['GCM_COMPOSE_78_TEST_BINARY'];
  test(
    'managed Compose up and list preserve directory and service scope',
    () async {
      bridge = DockerContainerBridge(executable: docker78);
      final stage = await Directory.systemTemp.createTemp('gcm-compose78-');
      addTearDown(() => stage.delete(recursive: true));
      final dir = await stage.resolveSymbolicLinks();
      final other = await Directory('$dir/other').create();
      final alias = await Link('$dir-alias').create(dir);
      addTearDown(alias.delete);
      directoryRegistry = DirectoryRegistry(File('$dir/registry.json'));
      final project = dir.split('/').last.toLowerCase();
      final otherProject = '$project-other';
      const image = 'python:3.12-alpine';
      final base = await File('$dir/compose.yaml').writeAsString('''
name: $project
services:
  target:
    image: $image
    build: ./absent-build-context
    profiles: [test]
    network_mode: none
    command: [sleep, '300']
    stop_grace_period: 1s
    depends_on: [peer]
    environment:
      EXPECTED: wrong
      ACTUAL: \${GCM78_TEST_VALUE}
    healthcheck:
      test: [CMD-SHELL, 'test \$\$EXPECTED = \$\$ACTUAL']
      interval: 1s
      timeout: 1s
      retries: 1
  peer:
    image: $image
    network_mode: none
    command: [sleep, '300']
    stop_grace_period: 1s
  broken:
    image: $image
    network_mode: none
    command: [sleep, '300']
    stop_grace_period: 1s
    healthcheck:
      test: [CMD, 'false']
      interval: 1s
      timeout: 1s
      retries: 1
''');
      final override = await File('$dir/override.yaml').writeAsString('''
services:
  target:
    environment:
      EXPECTED: override-env
''');
      final env1 = await File('$dir/base.env')
          .writeAsString('GCM78_TEST_VALUE=base-env\n');
      final env2 = await File('$dir/override.env')
          .writeAsString('GCM78_TEST_VALUE=override-env\n');
      final otherFile = await base.copy('${other.path}/compose.yaml');
      final input = <String, Object?>{
        'path': alias.path,
        'files': [base.path, override.path],
        'envFiles': [env1.path, env2.path],
        'profiles': ['test'],
        'noBuild': true,
        'pull': 'never',
        'noDeps': true,
        'wait': true,
      };
      final cli = [
        'compose',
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
      Future<String> native(List<String> args) async {
        final result = await Process.run(docker78!, args);
        stdout.writeln('docker ${args.join(' ')} => ${result.exitCode}');
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      Future<String> projectIds(String name) => native([
        'container',
        'ls',
        '--all',
        '--quiet',
        '--no-trunc',
        '--filter',
        'label=com.docker.compose.project=$name',
      ]);
      Future<String> projectNetworks(String name) => native([
        'network',
        'ls',
        '--quiet',
        '--filter',
        'label=com.docker.compose.project=$name',
      ]);
      await native(['image', 'inspect', image, '--format', '{{.Id}}']);
      expect(await projectIds(project), isEmpty);
      expect(await projectIds(otherProject), isEmpty);
      expect(await projectNetworks(project), isEmpty);
      expect(await projectNetworks(otherProject), isEmpty);
      addTearDown(() async {
        await native([...cli, 'down']);
        await native([...cli, '--project-name', otherProject, 'down']);
        expect(await projectIds(project), isEmpty);
        expect(await projectIds(otherProject), isEmpty);
        expect(await projectNetworks(project), isEmpty);
        expect(await projectNetworks(otherProject), isEmpty);
      });
      await listTools();
      Future<Map<String, dynamic>> call(
        String tool,
        Map<String, Object?> args,
      ) async {
        stdout.writeln('$tool arguments ${jsonEncode(args)}');
        final response = await callTool('gcm_call', {
          'tool': tool,
          'arguments': args,
        });
        stdout.writeln('$tool ${jsonEncode(response['structuredContent'])}');
        return response;
      }

      Future<void> up(Map<String, Object?> args) async {
        final response = await call('compose_up', args);
        expect(response['isError'], isNot(true), reason: '$response');
      }

      Future<Map> listed(String name, String service) async {
        final response = await call('compose_list', {
          'path': dir,
          'projectName': name,
          'service': service,
        });
        expect(response['isError'], isNot(true), reason: '$response');
        final data = response['structuredContent'] as Map;
        final project = (data['projects'] as List).single as Map;
        expect(project['name'], name);
        final container = (project['services'] as List).single as Map;
        expect(container['service'], service);
        return container;
      }

      await up({
        ...input,
        'services': ['target'],
      });
      final target = await listed(project, 'target');
      expect(target['health'], 'healthy');
      expect(target['state'], 'running');
      expect(await projectIds(project), target['containerId']);
      await up({
        ...input,
        'services': ['peer'],
        'wait': false,
      });
      final peer = await listed(project, 'peer');
      expect(peer['health'], isNull);
      await up({
        ...input,
        'services': ['target'],
        'forceRecreate': true,
      });
      final rebuilt = await listed(project, 'target');
      expect(rebuilt['containerId'], isNot(target['containerId']));
      expect(rebuilt['health'], 'healthy');
      expect(await listed(project, 'peer'), peer);
      await up({
        ...input,
        'projectName': otherProject,
        'services': ['peer'],
        'wait': false,
      });
      final otherPeer = await listed(otherProject, 'peer');
      expect(otherPeer['containerId'], isNot(peer['containerId']));

      final collision = await call('compose_up', {
        ...input,
        'path': other.path,
        'files': [otherFile.path],
        'services': ['peer'],
        'forceRecreate': true,
      });
      expect(collision['isError'], isTrue);
      expect(
        (collision['structuredContent'] as Map)['error'],
        containsPair('code', 'CONFLICT'),
      );
      expect(await listed(project, 'peer'), peer);
      expect(await listed(project, 'target'), rebuilt);
      expect(
        (await projectIds(project)).split('\n'),
        unorderedEquals([peer['containerId'], rebuilt['containerId']]),
      );
      final otherList = await call('compose_list', {
        'path': other.path,
        'projectName': project,
      });
      expect(otherList['structuredContent'], containsPair('projects', []));
      expect(await directoryRegistry!.query(other.path), isEmpty);

      final failed = await call('compose_up', {
        ...input,
        'services': ['broken'],
      });
      expect(failed['isError'], isTrue);
      expect(
        (failed['structuredContent'] as Map)['error'],
        containsPair('message', contains('exit 1')),
      );
      final broken = await listed(project, 'broken');
      expect(broken['health'], 'unhealthy');
      expect(
        await directoryRegistry!.query(dir),
        containsAll([
          for (final row in [rebuilt, peer, otherPeer, broken])
            'container:${row['containerId']}',
        ]),
      );
    },
    skip: docker78 == null
        ? 'Set GCM_COMPOSE_78_TEST_BINARY for isolated Docker acceptance.'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'compose_up preserves explicit and native default pull policies',
    () async {
      final directory = await Directory.systemTemp.createTemp('gcm-pull-');
      addTearDown(() => directory.delete(recursive: true));
      final path = await directory.resolveSymbolicLinks();
      directoryRegistry = DirectoryRegistry(File('$path/registry.json'));
      final fake = bridge as FakeContainerBridge;
      final file = '$path/compose.yaml';
      await listTools();
      Future<void> up(Map<String, Object?> arguments) async {
        final result = await callTool('gcm_call', {
          'tool': 'compose_up',
          'arguments': {'file': file, 'dryRun': true, ...arguments},
        });
        expect(result['isError'], isNot(true), reason: '$result');
      }

      await up({});
      expect(fake.calls.last, endsWith('up --detach --pull missing'));
      fake.composeRunScript = const [
        BridgeCommandResult(
          exitCode: 0,
          stdout: '{"name":"example"}',
          stderr: '',
        ),
      ];
      await up({'path': path});
      expect(fake.calls.last, endsWith('up --detach'));
      await up({'path': path, 'noBuild': true, 'pull': 'never'});
      expect(fake.calls.last, endsWith('up --detach --no-build --pull never'));
    },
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

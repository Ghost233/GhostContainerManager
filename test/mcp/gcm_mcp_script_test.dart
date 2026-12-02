import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  late String dart;

  setUpAll(() {
    final sdk = Platform.environment['GCM_FLUTTER_SDK'];
    var directory = File(Platform.resolvedExecutable).parent;
    while (sdk == null && directory.parent.path != directory.path) {
      if (File('${directory.path}/bin/dart').existsSync()) break;
      directory = directory.parent;
    }
    dart = '${sdk ?? directory.path}/bin/dart';
  });

  Future<(int, Map<String, dynamic>)> run(
    int port,
    List<String> operation,
    Map<String, dynamic> arguments,
  ) async {
    final process = await Process.start(dart, [
      'scripts/gcm_mcp.dart',
      '--endpoint',
      'http://127.0.0.1:$port/mcp',
      ...operation,
    ]);
    final output = utf8.decoder.bind(process.stdout).join();
    final errors = utf8.decoder.bind(process.stderr).join();
    process.stdin.write(jsonEncode({'arguments': arguments}));
    await process.stdin.close();
    final status = await process.exitCode;
    expect(await errors, isEmpty);
    return (status, jsonDecode(await output) as Map<String, dynamic>);
  }

  test(
    'project entry preserves tool results, exits and protocol errors',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const error = {
        'code': -32602,
        'message': 'invalid params',
        'data': {'field': 'arguments'},
      };
      const result = {
        'content': [
          {'type': 'text', 'text': 'existing GCM response'},
        ],
        'structuredContent': {
          'exitCode': 65,
          'stdout': 'business output',
          'stderr': 'business diagnostics',
        },
      };
      const toolError = {
        'content': [
          {'type': 'text', 'text': 'invalid argument'},
        ],
        'structuredContent': {
          'error': {'code': 'INVALID_ARGUMENT'},
        },
        'isError': true,
      };
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'DELETE') {
          expect(request.headers.value('mcp-session-id'), 'script-test');
          await response.close();
          return;
        }
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final id = body['id'];
        final reply = <String, Object?>{'jsonrpc': '2.0', 'id': id};
        switch (body['method']) {
          case 'initialize':
            response.headers.set('mcp-session-id', 'script-test');
            reply['result'] = {'protocolVersion': '2025-06-18'};
          case 'notifications/initialized':
            response.statusCode = HttpStatus.accepted;
            await response.close();
            return;
          case 'tools/call':
            expect(request.headers.value('mcp-session-id'), 'script-test');
            expect(request.headers.value('mcp-protocol-version'), '2025-06-18');
            final params = body['params'] as Map;
            if (params['name'] == 'gcm_help') {
              expect(params['arguments'], {'domain': 'compose'});
              reply['error'] = error;
              response.statusCode = HttpStatus.badRequest;
            } else {
              expect(params['name'], 'gcm_call');
              final arguments = params['arguments'] as Map;
              expect(arguments['tool'], 'container_exec');
              reply['result'] = (arguments['arguments'] as Map).isEmpty
                  ? toolError
                  : result;
            }
        }
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode(reply));
        await response.close();
      });

      final (protocolStatus, protocolResponse) = await run(
        server.port,
        ['help'],
        {'domain': 'compose'},
      );
      expect(protocolStatus, 70);
      expect(protocolResponse, {'outcome': 'protocol_error', 'error': error});

      final (toolStatus, toolResponse) = await run(server.port, [
        'call',
        'container_exec',
      ], {});
      expect(toolStatus, 65);
      expect(toolResponse, {'outcome': 'tool_error', 'result': toolError});

      final (businessStatus, businessResponse) = await run(
        server.port,
        ['call', 'container_exec'],
        {'id': 'fixture'},
      );
      expect(businessStatus, 65);
      expect(businessResponse, {
        'outcome': 'business_exit',
        'businessExitCode': 65,
        'result': result,
      });
    },
  );

  test('project entry reports transport failure as structured JSON', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.write('fixture unavailable');
      await request.response.close();
    });
    final (status, response) = await run(server.port, ['help'], {});
    expect(status, 69);
    expect(response, {
      'outcome': 'transport_error',
      'error': {
        'message': 'HTTP 503',
        'httpStatus': 503,
        'body': 'fixture unavailable',
      },
    });
  });
}

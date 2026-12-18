import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/mcp/stdio_proxy.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

/// stdio thin-proxy evidence: the proxy forwards newline-delimited JSON-RPC
/// to the Streamable HTTP endpoint, tracks the session, and returns the
/// same structured results a stdio MCP client would see.
void main() {
  late GcmMcpServer server;

  setUp(() async {
    server = GcmMcpServer(
      systemService: SystemService(bridge: FakeContainerBridge()),
      containerService: ContainerService(bridge: FakeContainerBridge()),
      port: 0,
      enableJsonResponse: true,
    );
    await server.start();
  });

  tearDown(() async {
    await server.stop();
  });

  test('forward: initialize → notification 202 → tools/call 结构化结果', () async {
    final proxy = McpStdioProxy(port: server.boundPort);

    final initResponse = await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': <String, dynamic>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, dynamic>{},
          'clientInfo': <String, dynamic>{
            'name': 'stdio-e2e',
            'version': '0.0.0',
          },
        },
      }),
    );
    expect(initResponse, isNotNull);
    final init = jsonDecode(initResponse!) as Map<String, dynamic>;
    expect((init['result'] as Map)['protocolVersion'], isNotNull);

    // Notifications produce no stdout line (HTTP 202).
    final notification = await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      }),
    );
    expect(notification, isNull);

    final callResponse = await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': <String, dynamic>{
          'name': 'gcm_call',
          'arguments': <String, dynamic>{
            'tool': 'system_status',
            'arguments': <String, dynamic>{},
          },
        },
      }),
    );
    expect(callResponse, isNotNull);
    final call = jsonDecode(callResponse!) as Map<String, dynamic>;
    final structured =
        (call['result'] as Map)['structuredContent'] as Map<String, dynamic>;
    expect(structured['level'], 'ready');
    expect(structured['cliVersion'], '29.8.2');
  });

  test('forward: SSE 响应解包最后一个 data 行', () async {
    // Rebuild a server without enableJsonResponse so replies come as SSE.
    await server.stop();
    server = GcmMcpServer(
      systemService: SystemService(bridge: FakeContainerBridge()),
      containerService: ContainerService(bridge: FakeContainerBridge()),
      port: 0,
    );
    await server.start();
    final proxy = McpStdioProxy(port: server.boundPort);

    final initResponse = await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': <String, dynamic>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, dynamic>{},
          'clientInfo': <String, dynamic>{
            'name': 'stdio-sse',
            'version': '0.0.0',
          },
        },
      }),
    );
    expect(initResponse, isNotNull);
    final init = jsonDecode(initResponse!) as Map<String, dynamic>;
    expect(init['result'], isNotNull);
  });

  test('UTF-8 非 ASCII 路径（/Volumes/外挂/测试）不崩溃并正常转发', () async {
    final proxy = McpStdioProxy(port: server.boundPort);
    addTearDown(proxy.close);

    await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': <String, dynamic>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, dynamic>{},
          'clientInfo': <String, dynamic>{'name': 'utf8-test', 'version': '1'},
        },
      }),
    );
    await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      }),
    );

    final response = await proxy.forward(
      jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': <String, dynamic>{
          'name': 'gcm_call',
          'arguments': <String, dynamic>{
            'tool': 'container_inspect',
            'arguments': <String, dynamic>{'id': '/Volumes/外挂/测试'},
          },
        },
      }),
    );
    expect(response, isNotNull);
    final decoded = jsonDecode(response!) as Map<String, dynamic>;
    expect(decoded['id'], 2);
    expect(decoded['result'], isNotNull);
  });

  test('run() 并发派发、逐帧转发 SSE、断连报错并保留 id、EOF 发 DELETE', () async {
    final slowStarted = Completer<void>();
    final releaseSlow = Completer<void>();
    var cancelReceived = false;
    var deleteReceived = false;

    final mockHttp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockHttp.close(force: true));

    mockHttp.listen((HttpRequest req) async {
      final body = await utf8.decoder.bind(req).join();
      if (req.method == 'DELETE') {
        deleteReceived = req.headers.value('mcp-session-id') == 'sess-1';
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }

      final rpc = jsonDecode(body) as Map<String, dynamic>;
      final method = rpc['method'];
      if (method == 'initialize') {
        req.response.statusCode = 200;
        req.response.headers.set('mcp-session-id', 'sess-1');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'result': <String, Object?>{'protocolVersion': '2025-06-18'},
          }),
        );
        await req.response.close();
        return;
      }

      if (method == 'notifications/cancelled') {
        cancelReceived = true;
        if (!releaseSlow.isCompleted) releaseSlow.complete();
        req.response.statusCode = 202;
        await req.response.close();
        return;
      }

      if (method == 'tools/call') {
        req.response.statusCode = 200;
        req.response.bufferOutput = false;
        req.response.headers.contentType = ContentType('text', 'event-stream');
        req.response.write(
          'data: ${jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'method': 'notifications/progress',
            'params': <String, Object?>{'progress': 1},
          })}\n\n',
        );
        await req.response.flush();
        if (!slowStarted.isCompleted) slowStarted.complete();
        await releaseSlow.future;
        req.response.write(
          'data: ${jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'result': <String, Object?>{'ok': true},
          })}\n\n',
        );
        await req.response.close();
        return;
      }
    });

    final inputController = StreamController<List<int>>();
    final emitted = <String>[];
    final proxy = McpStdioProxy(port: mockHttp.port);

    final runFuture = proxy.run(
      input: inputController.stream,
      onLine: emitted.add,
    );

    void sendLine(Map<String, Object?> msg) {
      inputController.add(utf8.encode('${jsonEncode(msg)}\n'));
    }

    sendLine({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {'protocolVersion': '2025-06-18'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Start slow SSE call
    sendLine({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {}});
    await slowStarted.future;

    // Progress notification should already be emitted before slow call finishes.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(emitted.any((l) => l.contains('notifications/progress')), isTrue);

    // Send cancellation while slow call is still open; must not deadlock!
    sendLine({
      'jsonrpc': '2.0',
      'method': 'notifications/cancelled',
      'params': {'requestId': 2},
    });
    await inputController.close();
    await runFuture;

    expect(cancelReceived, isTrue);
    expect(deleteReceived, isTrue);
    expect(emitted.any((l) => l.contains('"id":2')), isTrue);
  });

  test('连接被拒绝时返回带原请求 id 的 JSON-RPC 错误', () async {
    final unused = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final closedPort = unused.port;
    await unused.close();

    final proxy = McpStdioProxy(port: closedPort);
    addTearDown(proxy.close);

    final errLine = await proxy.forward(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': 99,
        'method': 'initialize',
      }),
    );
    expect(errLine, isNotNull);
    final decoded = jsonDecode(errLine!) as Map<String, dynamic>;
    expect(decoded['id'], 99);
    expect((decoded['error'] as Map)['code'], -32000);
    expect((decoded['error'] as Map)['message'], contains('无法连接'));
  });

  test('resolveMcpEndpoint 支持 --endpoint-file、默认发现文件与 35731 回退', () async {
    final tempDir = await Directory.systemTemp.createTemp('gcm-endpoint-test-');
    addTearDown(() => tempDir.delete(recursive: true));

    final explicitFile = File('${tempDir.path}/custom-endpoint.json')
      ..writeAsStringSync(
        jsonEncode({'port': 41234, 'url': 'http://127.0.0.1:41234/mcp'}),
      );
    expect(
      resolveMcpEndpoint(['--endpoint-file', explicitFile.path]),
      Uri.parse('http://127.0.0.1:41234/mcp'),
    );

    final defaultFile = File('${tempDir.path}/mcp-endpoint.json')
      ..writeAsStringSync(jsonEncode({'port': 42345}));
    expect(
      resolveMcpEndpoint([], defaultEndpointFile: defaultFile, environment: {}),
      Uri.parse('http://127.0.0.1:42345/mcp'),
    );

    final missingFile = File('${tempDir.path}/missing.json');
    expect(
      resolveMcpEndpoint([], defaultEndpointFile: missingFile, environment: {}),
      Uri.parse('http://127.0.0.1:35731/mcp'),
    );
  });
}

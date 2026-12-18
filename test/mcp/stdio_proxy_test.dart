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

  test('resolveMcpEndpoint 校验 loopback http URL 与 pid 存活', () async {
    final tempDir = await Directory.systemTemp.createTemp('gcm-ep-val-');
    addTearDown(() => tempDir.delete(recursive: true));

    // Reject non-http, non-loopback, and userinfo URLs.
    for (final badUrl in const [
      'https://127.0.0.1:41234/mcp',
      'http://192.168.1.5:41234/mcp',
      'http://127.0.0.1:41234@evil.example/mcp',
      'file:///etc/passwd',
    ]) {
      final f = File('${tempDir.path}/bad.json')
        ..writeAsStringSync(jsonEncode({'url': badUrl, 'port': 41234}));
      expect(
        resolveMcpEndpoint([], defaultEndpointFile: f, environment: {}),
        Uri.parse('http://127.0.0.1:35731/mcp'),
        reason: 'default file with $badUrl must fall back',
      );
      expect(
        () => resolveMcpEndpoint(['--endpoint-file', f.path], environment: {}),
        throwsFormatException,
        reason: 'explicit --endpoint-file with $badUrl must throw',
      );
    }

    // Accept localhost and [::1] with alive PID.
    final ipv6File = File('${tempDir.path}/ipv6.json')
      ..writeAsStringSync(
        jsonEncode({'url': 'http://[::1]:43210/mcp', 'pid': pid}),
      );
    expect(
      resolveMcpEndpoint([], defaultEndpointFile: ipv6File, environment: {}),
      Uri.parse('http://[::1]:43210/mcp'),
    );

    // Stale file with dead PID is ignored (both injected check and real exited PID).
    final staleFile = File('${tempDir.path}/stale.json')
      ..writeAsStringSync(
        jsonEncode({'url': 'http://127.0.0.1:44444/mcp', 'pid': 123456}),
      );
    expect(
      resolveMcpEndpoint(
        ['--endpoint-file', staleFile.path],
        environment: {},
        isPidAlive: (_) => false,
      ),
      Uri.parse('http://127.0.0.1:35731/mcp'),
    );

    final exited = await Process.start('/usr/bin/true', const []);
    final deadPid = exited.pid;
    await exited.exitCode;
    final realStale = File('${tempDir.path}/real-stale.json')
      ..writeAsStringSync(
        jsonEncode({'url': 'http://127.0.0.1:45555/mcp', 'pid': deadPid}),
      );
    expect(
      resolveMcpEndpoint([], defaultEndpointFile: realStale, environment: {}),
      Uri.parse('http://127.0.0.1:35731/mcp'),
    );
  });

  test('流水线 initialize + notifications/initialized + ping 严格串行初始化', () async {
    final initStarted = Completer<void>();
    final releaseInit = Completer<void>();
    final received = <({String? method, String? sessionId})>[];
    final mockHttp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockHttp.close(force: true));

    mockHttp.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      if (req.method == 'DELETE') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      final rpc = jsonDecode(body) as Map<String, dynamic>;
      final method = rpc['method'] as String?;
      received.add((
        method: method,
        sessionId: req.headers.value('mcp-session-id'),
      ));
      if (method == 'initialize') {
        if (!initStarted.isCompleted) initStarted.complete();
        await releaseInit.future;
        req.response.headers.set('mcp-session-id', 'sess-pipe');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'result': {'protocolVersion': '2025-06-18'},
          }),
        );
      } else if (method == 'notifications/initialized') {
        req.response.statusCode = 202;
      } else {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'jsonrpc': '2.0', 'id': rpc['id'], 'result': {}}),
        );
      }
      await req.response.close();
    });

    final input = StreamController<List<int>>();
    final emitted = <String>[];
    final proxy = McpStdioProxy(port: mockHttp.port);
    final runFuture = proxy.run(input: input.stream, onLine: emitted.add);

    input.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}})}\n'
        '${jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'})}\n'
        '${jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'ping'})}\n',
      ),
    );
    await input.close();

    await initStarted.future;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(received.map((r) => r.method), ['initialize']);

    releaseInit.complete();
    await runFuture;

    expect(received.map((r) => r.method), [
      'initialize',
      'notifications/initialized',
      'ping',
    ]);
    expect(received[1].sessionId, 'sess-pipe');
    expect(received[2].sessionId, 'sess-pipe');
    expect(emitted.length, 2);
  });

  test(
    '404 / 400(session) / 重启连接拒绝时重读端点并重放 initialize+initialized 重试一次',
    () async {
      Future<(HttpServer, List<String>)> startMock({
        required String sessionId,
        bool Function(int callNum)? fail404,
        bool Function(int callNum)? fail400Session,
      }) async {
        final log = <String>[];
        var callNum = 0;
        final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => http.close(force: true));
        http.listen((req) async {
          final body = await utf8.decoder.bind(req).join();
          if (req.method == 'DELETE') {
            req.response.statusCode = 200;
            await req.response.close();
            return;
          }
          final rpc = jsonDecode(body) as Map<String, dynamic>;
          final method = rpc['method'] as String;
          log.add('$method:${req.headers.value('mcp-session-id') ?? '-'}');
          if (method == 'initialize') {
            req.response.headers.set('mcp-session-id', sessionId);
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': rpc['id'],
                'result': {'protocolVersion': '2025-06-18'},
              }),
            );
          } else if (method == 'notifications/initialized') {
            req.response.statusCode = 202;
          } else {
            callNum++;
            if (fail404?.call(callNum) == true) {
              req.response.statusCode = 404;
              req.response.write('Session not found');
            } else if (fail400Session?.call(callNum) == true) {
              req.response.statusCode = 400;
              req.response.write('Bad Request: No valid session ID provided');
            } else {
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'id': rpc['id'],
                  'result': {'session': sessionId},
                }),
              );
            }
          }
          await req.response.close();
        });
        return (http, log);
      }

      final (s1, log1) = await startMock(
        sessionId: 's1',
        fail404: (n) => n == 1,
      );
      final (s2, log2) = await startMock(
        sessionId: 's2',
        fail400Session: (n) => n == 2,
      );
      final (s3, log3) = await startMock(sessionId: 's3');

      var activeEndpoint = Uri.parse('http://127.0.0.1:${s1.port}/mcp');
      final proxy = McpStdioProxy(
        endpoint: activeEndpoint,
        resolveEndpoint: () => activeEndpoint,
      );
      addTearDown(proxy.close);

      final emitted = <String>[];
      final initOut = await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'}),
      );
      expect(initOut, isNotNull);
      await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
      );

      // Switch endpoint file target to s2; s1 returns 404 -> proxy recovers onto s2.
      activeEndpoint = Uri.parse('http://127.0.0.1:${s2.port}/mcp');
      final res1 = await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'ping'}),
      );
      emitted.add(res1!);
      expect((jsonDecode(res1) as Map)['id'], 2);
      expect(((jsonDecode(res1) as Map)['result'] as Map)['session'], 's2');
      expect(log2, ['initialize:-', 'notifications/initialized:s2', 'ping:s2']);

      // s2 returns 400 mentioning session on call 2 -> proxy recovers onto s2 again.
      final res2 = await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 3, 'method': 'ping'}),
      );
      expect(((jsonDecode(res2!) as Map)['result'] as Map)['session'], 's2');

      // Stop s2 and point endpoint to s3 -> stale keep-alive / connection refused triggers recovery onto s3.
      await s2.close(force: true);
      activeEndpoint = Uri.parse('http://127.0.0.1:${s3.port}/mcp');
      final res3 = await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 4, 'method': 'ping'}),
      );
      expect(res3, isNotNull);
      expect(
        ((jsonDecode(res3!) as Map)['result'] as Map?)?['session'],
        's3',
        reason: res3,
      );
      expect(log3, ['initialize:-', 'notifications/initialized:s3', 'ping:s3']);

      // Fresh-socket connection refused (no keep-alive) also triggers recovery.
      final (s4, log4) = await startMock(sessionId: 's4');
      await s3.close(force: true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      activeEndpoint = Uri.parse('http://127.0.0.1:${s4.port}/mcp');
      final res4 = await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 5, 'method': 'ping'}),
      );
      expect(
        ((jsonDecode(res4!) as Map)['result'] as Map?)?['session'],
        's4',
        reason: res4,
      );
      expect(log4, ['initialize:-', 'notifications/initialized:s4', 'ping:s4']);
      expect(log1, ['initialize:-', 'notifications/initialized:s1', 'ping:s1']);
    },
  );

  test('持续 404 不陷入无限重试循环，仅恢复一次后返回错误', () async {
    var initCount = 0;
    final mockHttp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockHttp.close(force: true));
    mockHttp.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      if (req.method == 'DELETE') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      final rpc = jsonDecode(body) as Map<String, dynamic>;
      if (rpc['method'] == 'initialize') {
        initCount++;
        req.response.headers.set('mcp-session-id', 's-$initCount');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'jsonrpc': '2.0', 'id': rpc['id'], 'result': {}}),
        );
      } else {
        req.response.statusCode = 404;
        req.response.write('still gone');
      }
      await req.response.close();
    });

    final proxy = McpStdioProxy(port: mockHttp.port);
    addTearDown(proxy.close);
    await proxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'}),
    );
    final err = await proxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'id': 7, 'method': 'ping'}),
    );
    expect(initCount, 2); // initial + exactly one replay
    expect((jsonDecode(err!) as Map)['id'], 7);
    expect(
      ((jsonDecode(err) as Map)['error'] as Map)['message'],
      contains('404'),
    );
  });

  test(
    '非会话类 HTTP 400（Parse error）不触发重连，且 close() 对挂起 DELETE 有 2s 超时',
    () async {
      var initCount = 0;
      final deleteRelease = Completer<void>();
      addTearDown(() {
        if (!deleteRelease.isCompleted) deleteRelease.complete();
      });
      final mockHttp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => mockHttp.close(force: true));
      mockHttp.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        if (req.method == 'DELETE') {
          await deleteRelease.future;
          try {
            await req.response.close();
          } on Object {
            // Proxy timed out and closed.
          }
          return;
        }
        final rpc = jsonDecode(body) as Map<String, dynamic>;
        if (rpc['method'] == 'initialize') {
          initCount++;
          req.response.headers.set('mcp-session-id', 's-$initCount');
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({'jsonrpc': '2.0', 'id': rpc['id'], 'result': {}}),
          );
        } else {
          req.response.statusCode = 400;
          req.response.write('Parse error');
        }
        await req.response.close();
      });

      final proxy = McpStdioProxy(port: mockHttp.port);
      await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'}),
      );
      final err = await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'id': 8, 'method': 'ping'}),
      );
      expect(initCount, 1);
      expect(
        ((jsonDecode(err!) as Map)['error'] as Map)['message'],
        contains('Parse error'),
      );

      final sw = Stopwatch()..start();
      await proxy.close().timeout(const Duration(seconds: 4));
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 4)));
    },
  );

  test('EOF 中止挂起请求不僵死，非 200 通知不回错，多行响应归一为单行 NDJSON，非法 UTF-8 与非 String protocolVersion 安全', () async {
    final hangReleased = Completer<void>();
    addTearDown(() {
      if (!hangReleased.isCompleted) hangReleased.complete();
    });
    final mockHttp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockHttp.close(force: true));
    mockHttp.listen((req) async {
      final body = await const Utf8Decoder(allowMalformed: true)
          .bind(req)
          .join();
      if (req.method == 'DELETE') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      final rpc = jsonDecode(body) as Map<String, dynamic>;
      switch (rpc['method']) {
        case 'notifications/fail':
          req.response.statusCode = 500;
          req.response.write('boom');
          await req.response.close();
        case 'multiline_json':
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            '{\n  "jsonrpc": "2.0",\n  "id": 10,\n  "result": {"protocolVersion": 123, "ok": true}\n}\n',
          );
          await req.response.close();
        case 'multiline_sse_bad_json':
          req.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          req.response.add(<int>[
            ...utf8.encode('data: not-json-line1\ndata: line2'),
            0xff,
            0xfe,
            ...utf8.encode('\r\n\n'),
          ]);
          await req.response.close();
        case 'hang':
          await hangReleased.future;
          try {
            await req.response.close();
          } on Object {
            // Client already aborted on EOF.
          }
      }
    });

    final proxy = McpStdioProxy(
      port: mockHttp.port,
      eofGraceTimeout: const Duration(milliseconds: 100),
    );
    addTearDown(proxy.close);

    // Non-200 notification produces no stdout line.
    expect(
      await proxy.forward(
        jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/fail'}),
      ),
      isNull,
    );

    // Pretty-printed JSON with non-String protocolVersion becomes single-line valid JSON.
    final singleJson = await proxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'id': 10, 'method': 'multiline_json'}),
    );
    expect(singleJson, isNotNull);
    expect(singleJson!, isNot(contains('\n')));
    expect(singleJson, isNot(contains('\r')));
    expect((jsonDecode(singleJson) as Map)['id'], 10);

    // Multiline non-JSON SSE with malformed UTF-8 is normalized without throwing.
    final singleSse = await proxy.forward(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 11,
        'method': 'multiline_sse_bad_json',
      }),
    );
    expect(singleSse, isNotNull);
    expect(singleSse!, isNot(contains('\n')));
    expect(singleSse, isNot(contains('\r')));

    // EOF with hung in-flight POST aborts cleanly within grace timeout.
    final input = StreamController<List<int>>();
    final emitted = <String>[];
    final runFuture = proxy.run(input: input.stream, onLine: emitted.add);
    input.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': 99, 'method': 'hang'})}\n',
      ),
    );
    await input.close();
    await runFuture.timeout(const Duration(seconds: 2));
  });

  test('does not retry after HTTP 200 SSE mid-stream reset', () async {
    var toolCalls = 0;
    var initCalls = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    unawaited(
      server.forEach((req) async {
        if (req.method == 'DELETE') {
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }
        final rawBody = await utf8.decoder.bind(req).join();
        if (rawBody.trim().isEmpty) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final body = jsonDecode(rawBody) as Map;
        final method = body['method'] as String?;
        if (method == 'initialize') {
          initCalls++;
          req.response.headers.set('mcp-session-id', 's-$initCalls');
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': {'protocolVersion': '2025-06-18'},
            }),
          );
          await req.response.close();
          return;
        }
        if (method == 'notifications/initialized') {
          req.response.statusCode = HttpStatus.accepted;
          await req.response.close();
          return;
        }
        toolCalls++;
        final socket = await req.response.detachSocket(writeHeaders: false);
        final event =
            'data: ${jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/progress'})}\n\n';
        socket.write(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: text/event-stream; charset=utf-8\r\n'
          'Transfer-Encoding: chunked\r\n'
          '\r\n'
          '${event.length.toRadixString(16)}\r\n'
          '$event\r\n',
        );
        await socket.flush();
        socket.destroy();
      }),
    );

    final proxy = McpStdioProxy(port: server.port);
    addTearDown(proxy.close);
    await proxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'}),
    );
    await proxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
    );
    await proxy.forward(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {'name': 'gcm_call', 'arguments': <String, Object?>{}},
      }),
    );
    expect(initCalls, 1);
    expect(toolCalls, 1);

    // Pre-header FIN during a mutating gcm_call must not trigger replay either.
    var finCalls = 0;
    var finInits = 0;
    final finServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => finServer.close(force: true));
    unawaited(
      finServer.forEach((req) async {
        if (req.method == 'DELETE') {
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        final method = body['method'] as String?;
        if (method == 'initialize') {
          finInits++;
          req.response.headers.set('mcp-session-id', 'fin-$finInits');
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': {'protocolVersion': '2025-06-18'},
            }),
          );
          await req.response.close();
          return;
        }
        if (method == 'notifications/initialized') {
          req.response.statusCode = HttpStatus.accepted;
          await req.response.close();
          return;
        }
        finCalls++;
        final socket = await req.response.detachSocket(writeHeaders: false);
        await socket.close();
        socket.destroy();
      }),
    );
    final finProxy = McpStdioProxy(port: finServer.port);
    addTearDown(finProxy.close);
    await finProxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'}),
    );
    await finProxy.forward(
      jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
    );
    final finRes = await finProxy.forward(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {'name': 'gcm_call', 'arguments': <String, Object?>{}},
      }),
    );
    expect(finInits, 1);
    expect(finCalls, 1);
    expect((jsonDecode(finRes!) as Map)['error'], isA<Map>());
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

void main() {
  Future<HttpClientResponse> sendRaw(
    int port, {
    String method = 'POST',
    Map<String, String> headers = const {},
    Object? body,
  }) async {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:$port/mcp'),
    );
    req.followRedirects = false;
    headers.forEach((k, v) => req.headers.set(k, v));
    if (body != null) {
      final bytes = body is List<int> ? body : utf8.encode(jsonEncode(body));
      req.add(bytes);
    }
    return req.close();
  }

  Map<String, Object?> initBody([int id = 1]) => <String, Object?>{
    'jsonrpc': '2.0',
    'id': id,
    'method': 'initialize',
    'params': <String, Object?>{
      'protocolVersion': '2025-06-18',
      'capabilities': <String, Object?>{},
      'clientInfo': <String, Object?>{'name': 'sec-test', 'version': '1'},
    },
  };

  group('Origin & Host security', () {
    test(
      'rejects any Origin (including loopback) with 403 by default',
      () async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        addTearDown(server.stop);

        for (final origin in [
          'https://evil.example.com',
          'null',
          'http://localhost:3000',
          'http://127.0.0.1:8080',
          'http://[::1]:3000',
        ]) {
          final res = await sendRaw(
            server.boundPort,
            headers: {
              'content-type': 'application/json',
              'accept': 'application/json, text/event-stream',
              'origin': origin,
            },
            body: initBody(),
          );
          await res.drain<void>();
          expect(res.statusCode, 403, reason: 'Origin $origin must be 403');
          expect(res.headers.value('access-control-allow-origin'), isNull);
          expect(res.headers.value('access-control-expose-headers'), isNull);
        }
      },
    );

    test('allows only explicitly listed allowedOrigins', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        allowedOrigins: const {'http://localhost:3000'},
      );
      await server.start();
      addTearDown(server.stop);

      final allowed = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'origin': 'http://localhost:3000',
        },
        body: initBody(),
      );
      await allowed.drain<void>();
      expect(allowed.statusCode, 200);

      final denied = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'origin': 'http://127.0.0.1:8080',
        },
        body: initBody(),
      );
      await denied.drain<void>();
      expect(denied.statusCode, 403);
    });

    test('rejects spoofed Host header with 403', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);

      final res = await sendRaw(
        server.boundPort,
        headers: {
          'host': 'evil.example.com:${server.boundPort}',
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: initBody(),
      );
      await res.drain<void>();
      expect(res.statusCode, 403);
    });
  });

  group('Session limits & body limits', () {
    test('evicts LRU session when maxSessions exceeded', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        maxSessions: 2,
      );
      await server.start();
      addTearDown(server.stop);

      Future<String> newSession() async {
        final res = await sendRaw(
          server.boundPort,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json, text/event-stream',
          },
          body: initBody(),
        );
        await res.drain<void>();
        expect(res.statusCode, 200);
        return res.headers.value('mcp-session-id')!;
      }

      final s1 = await newSession();
      final s2 = await newSession();
      final s3 = await newSession();
      expect(s3, isNot(s1));

      // Wait briefly for async DELETE eviction to complete on backend.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final checkS1 = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': s1,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {'jsonrpc': '2.0', 'id': 2, 'method': 'ping'},
      );
      await checkS1.drain<void>();
      expect(checkS1.statusCode, 404);

      final checkS2 = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': s2,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {'jsonrpc': '2.0', 'id': 3, 'method': 'ping'},
      );
      await checkS2.drain<void>();
      expect(checkS2.statusCode, 200);
    });

    test('evicts session after idle TTL', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        sessionIdleTtl: const Duration(milliseconds: 80),
      );
      await server.start();
      addTearDown(server.stop);

      final initRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: initBody(),
      );
      await initRes.drain<void>();
      final sid = initRes.headers.value('mcp-session-id')!;

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final pingRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': sid,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {'jsonrpc': '2.0', 'id': 2, 'method': 'ping'},
      );
      await pingRes.drain<void>();
      expect(pingRes.statusCode, 404);
    });

    test('returns 413 when request body exceeds maxRequestBodyBytes', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        maxRequestBodyBytes: 64,
      );
      await server.start();
      addTearDown(server.stop);

      final res = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: List<int>.filled(128, 0x20),
      );
      await res.drain<void>();
      expect(res.statusCode, 413);
    });

    test('returns 408 when request body read times out', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        bodyReadTimeout: const Duration(milliseconds: 80),
      );
      await server.start();
      addTearDown(server.stop);

      final socket = await Socket.connect('127.0.0.1', server.boundPort);
      addTearDown(socket.destroy);
      socket.write(
        'POST /mcp HTTP/1.1\r\n'
        'Host: 127.0.0.1:${server.boundPort}\r\n'
        'Content-Type: application/json\r\n'
        'Accept: application/json, text/event-stream\r\n'
        'Content-Length: 100\r\n'
        '\r\n'
        '{"jsonrpc":',
      );
      await socket.flush();

      final responseText = await utf8.decoder
          .bind(socket)
          .join()
          .timeout(const Duration(seconds: 2));
      expect(responseText, startsWith('HTTP/1.1 408'));
    });

    test('onMutation fires only for successful non-read-only calls', () async {
      final mutations = <String>[];
      final bridge = FakeContainerBridge();
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: ContainerService(bridge: bridge),
        port: 0,
        enableJsonResponse: true,
        onMutation: mutations.add,
      );
      await server.start();
      addTearDown(server.stop);

      final initRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: initBody(),
      );
      await initRes.drain<void>();
      final sid = initRes.headers.value('mcp-session-id')!;

      final notifRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': sid,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
      );
      await notifRes.drain<void>();

      // Read-only call -> no mutation
      final roRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': sid,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'tools/call',
          'params': {
            'name': 'gcm_query',
            'arguments': {'tool': 'system_status', 'arguments': {}},
          },
        },
      );
      await roRes.drain<void>();
      expect(mutations, isEmpty);

      // Mutating call -> fires onMutation('container')
      final mutRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': sid,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {
          'jsonrpc': '2.0',
          'id': 3,
          'method': 'tools/call',
          'params': {
            'name': 'gcm_call',
            'arguments': {
              'tool': 'container_create',
              'arguments': {'image': 'alpine:latest', 'name': 'mut-test'},
            },
          },
        },
      );
      await mutRes.drain<void>();
      expect(mutations, ['container']);
    });
  });

  group('Hardening: malformed requests, backend auth, origins & concurrency', () {
    Future<String> sendRawHttp(int port, String rawRequest) async {
      final socket = await Socket.connect('127.0.0.1', port);
      addTearDown(socket.destroy);
      socket.write(rawRequest);
      await socket.flush();
      return utf8.decoder
          .bind(socket)
          .join()
          .timeout(const Duration(seconds: 2));
    }

    test('rejects duplicate Host, Origin, and Mcp-Session-Id headers with 400 and no zone leak', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
          allowedOrigins: const {'http://localhost:3000'},
        );
        await server.start();
        addTearDown(server.stop);
        final p = server.boundPort;

        final dupOrigin = await sendRawHttp(
          p,
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Origin: http://localhost:3000\r\n'
          'Origin: http://localhost:3000\r\n'
          'Content-Length: 2\r\n'
          'Connection: close\r\n'
          '\r\n{}',
        );
        expect(dupOrigin, startsWith('HTTP/1.1 400'));
        expect(dupOrigin, contains('duplicate header origin'));

        final dupSession = await sendRawHttp(
          p,
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Mcp-Session-Id: s1\r\n'
          'Mcp-Session-Id: s2\r\n'
          'Content-Length: 2\r\n'
          'Connection: close\r\n'
          '\r\n{}',
        );
        expect(dupSession, startsWith('HTTP/1.1 400'));
        expect(dupSession, contains('duplicate header mcp-session-id'));

        // dart:io HttpServer uses last-Host-wins during header parsing, so
        // request.headers['host'] only exposes the final Host value; a trailing
        // disallowed Host must still be rejected with 403.
        final dupHostEvilLast = await sendRawHttp(
          p,
          'OPTIONS /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Host: evil.example:$p\r\n'
          'Connection: close\r\n'
          '\r\n',
        );
        expect(dupHostEvilLast, startsWith('HTTP/1.1 403'));
      }, (error, _) => zoneErrors.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(zoneErrors, isEmpty);
    });

    test('rejects percent-encoded mismatched paths without throwing and handles encoded query', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        addTearDown(server.stop);
        final p = server.boundPort;

        for (final badPath in const [
          '/mcp%23foo',
          '/%25',
          '/mcp%5B',
          '/other',
        ]) {
          final res = await sendRawHttp(
            p,
            'GET $badPath HTTP/1.1\r\n'
            'Host: 127.0.0.1:$p\r\n'
            'Connection: close\r\n'
            '\r\n',
          );
          expect(
            res,
            startsWith('HTTP/1.1 404'),
            reason: 'path $badPath should be 404',
          );
        }

        final encodedQueryClient = HttpClient();
        addTearDown(() => encodedQueryClient.close(force: true));
        final req = await encodedQueryClient.postUrl(
          Uri.parse('http://127.0.0.1:$p/mcp?foo=bar%20baz&x=%25'),
        );
        req.headers
          ..contentType = ContentType.json
          ..set('accept', 'application/json, text/event-stream');
        req.write(jsonEncode(initBody()));
        final okRes = await req.close();
        await okRes.drain<void>();
        expect(okRes.statusCode, 200);
      }, (error, _) => zoneErrors.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(zoneErrors, isEmpty);
    });

    test('rejects chunked oversized body with 413 and survives abrupt socket reset', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
          maxRequestBodyBytes: 32,
        );
        await server.start();
        addTearDown(server.stop);
        final p = server.boundPort;

        final chunk = 'a' * 64;
        final res = await sendRawHttp(
          p,
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Content-Type: application/json\r\n'
          'Accept: application/json, text/event-stream\r\n'
          'Transfer-Encoding: chunked\r\n'
          'Connection: close\r\n'
          '\r\n'
          '${chunk.length.toRadixString(16)}\r\n'
          '$chunk\r\n'
          '0\r\n\r\n',
        );
        expect(res, startsWith('HTTP/1.1 413'));

        // Abruptly reset socket mid-body; server must stay alive without zone error.
        final resetSocket = await Socket.connect('127.0.0.1', p);
        resetSocket.write(
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Content-Length: 20\r\n'
          '\r\n'
          '{"partial":',
        );
        await resetSocket.flush();
        resetSocket.destroy();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final probe = await sendRaw(
          p,
          method: 'OPTIONS',
          headers: {'host': '127.0.0.1:$p'},
        );
        await probe.drain<void>();
        expect(probe.statusCode, 200);
      }, (error, _) => zoneErrors.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(zoneErrors, isEmpty);
    });

    test('rejects direct backend requests without internal auth token and direct OPTIONS with Origin', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final backendPort = server.debugBackendPort!;

      for (final method in const ['POST', 'GET', 'DELETE']) {
        final noToken = await sendRaw(
          backendPort,
          method: method,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json, text/event-stream',
          },
          body: method == 'POST' ? initBody() : null,
        );
        await noToken.drain<void>();
        expect(noToken.statusCode, 403, reason: 'direct $method without token');

        final badToken = await sendRaw(
          backendPort,
          method: method,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json, text/event-stream',
            'x-gcm-internal-auth': 'forged-token',
          },
          body: method == 'POST' ? initBody() : null,
        );
        await badToken.drain<void>();
        expect(badToken.statusCode, 403, reason: 'direct $method wrong token');
      }

      final directOptionsWithOrigin = await sendRaw(
        backendPort,
        method: 'OPTIONS',
        headers: {'origin': 'http://127.0.0.1:3000'},
      );
      await directOptionsWithOrigin.drain<void>();
      expect(directOptionsWithOrigin.statusCode, 403);

      // Spoofed x-gcm-internal-auth and Connection header on frontend must be stripped/replaced.
      final viaFrontend = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'x-gcm-internal-auth': 'spoofed',
          'connection': 'x-gcm-internal-auth, x-custom-hop',
          'x-custom-hop': 'drop-me',
          'keep-alive': 'timeout=5',
          'proxy-connection': 'keep-alive',
          'te': 'trailers',
        },
        body: initBody(),
      );
      await viaFrontend.drain<void>();
      expect(viaFrontend.statusCode, 200);
      expect(viaFrontend.headers.value('access-control-allow-origin'), isNull);
    });

    test('allows non-loopback allowedOrigins with case-insensitive scheme/host across OPTIONS/POST/GET/DELETE', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        allowedOrigins: const {'https://App.Example.com:8443'},
      );
      await server.start();
      addTearDown(server.stop);
      const mixedOrigin = 'HTTPS://app.example.COM:8443';

      final optRes = await sendRaw(
        server.boundPort,
        method: 'OPTIONS',
        headers: {
          'origin': mixedOrigin,
          'access-control-request-method': 'POST',
        },
      );
      await optRes.drain<void>();
      expect(optRes.statusCode, 200);
      expect(optRes.headers['access-control-allow-origin'], [mixedOrigin]);
      expect(optRes.headers.value('access-control-allow-credentials'), 'true');

      final initRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'origin': mixedOrigin,
        },
        body: initBody(),
      );
      await initRes.drain<void>();
      expect(initRes.statusCode, 200);
      expect(initRes.headers['access-control-allow-origin'], [mixedOrigin]);
      final sid = initRes.headers.value('mcp-session-id')!;

      // GET with Accept: application/json passes auth (406 from MCP backend, not 403) and preserves CORS.
      final getNonSse = await sendRaw(
        server.boundPort,
        method: 'GET',
        headers: {
          'accept': 'application/json',
          'origin': mixedOrigin,
          'mcp-session-id': sid,
          'mcp-protocol-version': '2025-06-18',
        },
      );
      await getNonSse.drain<void>();
      expect(getNonSse.statusCode, 406);
      expect(getNonSse.headers['access-control-allow-origin'], [mixedOrigin]);

      // Open standalone SSE GET (mcp_dart defers wire flush without EventStore until close/event).
      // Deleting the session closes the backend SSE stream, delivering 200 + CORS headers cleanly.
      final sseClient = HttpClient();
      addTearDown(() => sseClient.close(force: true));
      final sseReq = await sseClient.getUrl(
        Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
      );
      sseReq.headers
        ..set('accept', 'text/event-stream')
        ..set('origin', mixedOrigin)
        ..set('mcp-session-id', sid)
        ..set('mcp-protocol-version', '2025-06-18');
      final sseResFuture = sseReq.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final delRes = await sendRaw(
        server.boundPort,
        method: 'DELETE',
        headers: {
          'origin': mixedOrigin,
          'mcp-session-id': sid,
          'mcp-protocol-version': '2025-06-18',
        },
      );
      await delRes.drain<void>();
      expect(delRes.statusCode, inInclusiveRange(200, 299));
      expect(delRes.headers['access-control-allow-origin'], [mixedOrigin]);

      final sseRes = await sseResFuture.timeout(const Duration(seconds: 2));
      await sseRes.drain<void>();
      expect(sseRes.statusCode, 200);
      expect(sseRes.headers['access-control-allow-origin'], [mixedOrigin]);

      // Verify abrupt client disconnect on an open SSE GET leaks no zone error.
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final init2 = await sendRaw(
          server.boundPort,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json, text/event-stream',
            'origin': mixedOrigin,
          },
          body: initBody(2),
        );
        await init2.drain<void>();
        final sid2 = init2.headers.value('mcp-session-id')!;
        final disconnectClient = HttpClient();
        final req2 = await disconnectClient.getUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        );
        req2.headers
          ..set('accept', 'text/event-stream')
          ..set('origin', mixedOrigin)
          ..set('mcp-session-id', sid2)
          ..set('mcp-protocol-version', '2025-06-18');
        unawaited(req2.close().then<void>((_) {}, onError: (Object _) {}));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        disconnectClient.close(force: true);
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }, (error, _) => zoneErrors.add(error));
      expect(zoneErrors, isEmpty);

      final denied = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'origin': 'https://evil.example.com:8443',
        },
        body: initBody(),
      );
      await denied.drain<void>();
      expect(denied.statusCode, 403);
      expect(denied.headers.value('access-control-allow-origin'), isNull);
    });

    test(
      'concurrent start() rejects second call without leaking backend',
      () async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
        );
        addTearDown(server.stop);

        final first = server.start();
        await expectLater(server.start(), throwsStateError);
        await first;
        expect(server.running, isTrue);
      },
    );

    test(
      'rejects malformed Host headers and allows valid loopback variants',
      () async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        addTearDown(server.stop);
        final p = server.boundPort;

        for (final badHost in const [
          '[::1]evil',
          '[::1]:0',
          '[::1]:65536',
          '127.0.0.1:0',
          '127.0.0.1:65536',
          '127.0.0.1:abc',
          '127.0.0.1:+80',
          '127.0.0.1:',
          '127.0.0.1:80:80',
        ]) {
          final res = await sendRawHttp(
            p,
            'OPTIONS /mcp HTTP/1.1\r\n'
            'Host: $badHost\r\n'
            'Connection: close\r\n'
            '\r\n',
          );
          expect(
            res,
            startsWith('HTTP/1.1 403'),
            reason: 'Host $badHost must be 403',
          );
        }

        for (final goodHost in [
          '127.0.0.1',
          'LOCALHOST:$p',
          '[::1]',
          '[::1]:$p',
        ]) {
          final res = await sendRawHttp(
            p,
            'OPTIONS /mcp HTTP/1.1\r\n'
            'Host: $goodHost\r\n'
            'Connection: close\r\n'
            '\r\n',
          );
          expect(
            res,
            startsWith('HTTP/1.1 200'),
            reason: 'Host $goodHost must be 200',
          );
        }
      },
    );

    test('rejects Connection header attempting to strip MCP headers, traps direct backend zone errors, and waits for in-flight start on stop()', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
        );
        // Concurrent stop() while start() is in flight leaves server restartable.
        final firstStartError = server.start().then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        await server.stop();
        final startErr = await firstStartError;
        if (startErr != null) {
          expect(startErr, isA<StateError>());
        }
        expect(server.running, isFalse);

        await server.start();
        addTearDown(server.stop);
        final p = server.boundPort;
        final bp = server.debugBackendPort!;

        final stripSession = await sendRawHttp(
          p,
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Mcp-Session-Id: fake\r\n'
          'Connection: mcp-session-id, close\r\n'
          'Content-Length: 2\r\n'
          '\r\n{}',
        );
        expect(stripSession, startsWith('HTTP/1.1 400'));
        expect(stripSession, contains('Connection header'));

        final stripProto = await sendRawHttp(
          p,
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Connection: Mcp-Protocol-Version, close\r\n'
          'Content-Length: 2\r\n'
          '\r\n{}',
        );
        expect(stripProto, startsWith('HTTP/1.1 400'));

        // Direct hit to backend with duplicate Origin must not escape to outer zone.
        try {
          final sock = await Socket.connect('127.0.0.1', bp);
          sock.write(
            'POST /mcp HTTP/1.1\r\n'
            'Host: 127.0.0.1:$bp\r\n'
            'Origin: http://a.example\r\n'
            'Origin: http://b.example\r\n'
            'Content-Length: 2\r\n'
            'Connection: close\r\n'
            '\r\n{}',
          );
          await sock.flush();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          sock.destroy();
        } on Object catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }, (error, _) => zoneErrors.add(error));
      expect(zoneErrors, isEmpty);
    });
  });
}

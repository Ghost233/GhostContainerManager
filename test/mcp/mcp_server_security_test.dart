import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

void main() {
  Future<Set<int>> listeningTcpPortsForSelf() async {
    final result = await Process.run('/usr/sbin/lsof', <String>[
      '-nP',
      '-a',
      '-p',
      '$pid',
      '-iTCP',
      '-sTCP:LISTEN',
      '-Fn',
    ]);
    if (result.exitCode != 0 && (result.stdout as String).trim().isEmpty) {
      return const <int>{};
    }
    final ports = <int>{};
    for (final line in const LineSplitter().convert(result.stdout as String)) {
      if (!line.startsWith('n')) continue;
      final colonIdx = line.lastIndexOf(':');
      if (colonIdx == -1) continue;
      final parsed = int.tryParse(line.substring(colonIdx + 1));
      if (parsed != null) ports.add(parsed);
    }
    return ports;
  }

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
      expect(
        allowed.headers.value('access-control-expose-headers')?.toLowerCase(),
        contains('mcp-session-id'),
      );
      expect(allowed.headers.value('vary')?.toLowerCase(), contains('origin'));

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
      expect(server.debugActiveSessionCount, 2);

      // Eviction happens synchronously in the single HttpServer session map.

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

      final checkS3 = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': s3,
          'mcp-protocol-version': '2025-06-18',
        },
        body: {'jsonrpc': '2.0', 'id': 4, 'method': 'ping'},
      );
      await checkS3.drain<void>();
      expect(checkS3.statusCode, 200);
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
      expect(server.debugActiveSessionCount, 0);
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

        final dupProto = await sendRawHttp(
          p,
          'POST /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Mcp-Protocol-Version: 2025-06-18\r\n'
          'Mcp-Protocol-Version: 2025-03-26\r\n'
          'Content-Length: 2\r\n'
          'Connection: close\r\n'
          '\r\n{}',
        );
        expect(dupProto, startsWith('HTTP/1.1 400'));
        expect(dupProto, contains('duplicate header mcp-protocol-version'));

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

        // Note: dart:io parses request targets through Uri.parse before
        // emitting HttpRequest, which already normalizes unreserved escapes
        // (e.g. /%6dcp) and dot segments; reserved escapes and raw fragments
        // must still be rejected without double-decoding.
        for (final badPath in const [
          '/mcp%23foo',
          '/%25',
          '/mcp%5B',
          '/mcp%2F',
          '/mcp#frag',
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

    test('binds only a single listening TCP socket and ignores spoofed internal auth headers', () async {
      final portsBefore = Platform.isMacOS
          ? await listeningTcpPortsForSelf()
          : const <int>{};
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);

      if (Platform.isMacOS) {
        final portsAfterStart = await listeningTcpPortsForSelf();
        expect(portsAfterStart.difference(portsBefore), <int>{
          server.boundPort,
        });
      }

      final optionsWithDisallowedOrigin = await sendRaw(
        server.boundPort,
        method: 'OPTIONS',
        headers: {'origin': 'http://127.0.0.1:3000'},
      );
      await optionsWithDisallowedOrigin.drain<void>();
      expect(optionsWithDisallowedOrigin.statusCode, 403);
      expect(
        optionsWithDisallowedOrigin.headers.value(
          'access-control-allow-origin',
        ),
        isNull,
      );

      // Spoofed x-gcm-internal-auth and non-MCP Connection headers are ignored.
      final initRes = await sendRaw(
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
      await initRes.drain<void>();
      expect(initRes.statusCode, 200);
      expect(initRes.headers.value('access-control-allow-origin'), isNull);

      await server.stop();
      if (Platform.isMacOS) {
        final portsAfterStop = await listeningTcpPortsForSelf();
        expect(portsAfterStop.contains(server.boundPort), isFalse);
      }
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
      expect(
        optRes.headers.value('access-control-allow-methods'),
        contains('POST'),
      );
      expect(
        optRes.headers.value('access-control-allow-headers')?.toLowerCase(),
        contains('mcp-session-id'),
      );
      expect(
        optRes.headers.value('access-control-expose-headers')?.toLowerCase(),
        contains('mcp-session-id'),
      );
      expect(optRes.headers.value('vary')?.toLowerCase(), contains('origin'));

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
      'concurrent start() rejects second call without leaking socket',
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

    test('rejects Connection header attempting to strip MCP headers, traps malformed-header/body errors without zone leak, and waits for in-flight start on stop()', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: FakeContainerBridge()),
          containerService: ContainerService(bridge: FakeContainerBridge()),
          port: 0,
          enableJsonResponse: true,
          allowedOrigins: const {'http://localhost:3000'},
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

        // Duplicate Access-Control-Request-Headers must be accepted cleanly
        // (never crash via HttpHeaders.value) and never leak stack traces.
        final dupAcrh = await sendRawHttp(
          p,
          'OPTIONS /mcp HTTP/1.1\r\n'
          'Host: 127.0.0.1:$p\r\n'
          'Origin: http://localhost:3000\r\n'
          'Access-Control-Request-Headers: content-type\r\n'
          'Access-Control-Request-Headers: mcp-session-id, X-Custom-Header\r\n'
          'Connection: close\r\n'
          '\r\n',
        );
        expect(dupAcrh, startsWith('HTTP/1.1 200'));
        expect(dupAcrh.toLowerCase(), contains('x-custom-header'));

        // Malformed Content-Type, invalid JSON, and duplicate Origin must
        // return 400 without leaking internal stack traces or zone errors.
        for (final raw in <String>[
          'POST /mcp HTTP/1.1\r\n'
              'Host: 127.0.0.1:$p\r\n'
              'Accept: application/json, text/event-stream\r\n'
              'Content-Type: application/json; charset="unterminated\r\n'
              'Content-Length: 2\r\n'
              'Connection: close\r\n'
              '\r\n{}',
          'POST /mcp HTTP/1.1\r\n'
              'Host: 127.0.0.1:$p\r\n'
              'Accept: application/json, text/event-stream\r\n'
              'Content-Type: application/json\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: 2\r\n'
              'Connection: close\r\n'
              '\r\n{}',
          'POST /mcp HTTP/1.1\r\n'
              'Host: 127.0.0.1:$p\r\n'
              'Accept: application/json, text/event-stream\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: 5\r\n'
              'Connection: close\r\n'
              '\r\n{bad!',
          'POST /mcp HTTP/1.1\r\n'
              'Host: 127.0.0.1:$p\r\n'
              'Origin: http://a.example\r\n'
              'Origin: http://b.example\r\n'
              'Content-Length: 2\r\n'
              'Connection: close\r\n'
              '\r\n{}',
        ]) {
          final res = await sendRawHttp(p, raw);
          expect(res, startsWith('HTTP/1.1 400'));
          expect(res, isNot(contains('package:')));
          expect(res, isNot(contains('.dart:')));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }, (error, _) => zoneErrors.add(error));
      expect(zoneErrors, isEmpty);
    });

    test('caps concurrent initialize bursts at maxSessions, keeps healthy sessions on bad initialize, and cleans up on DELETE', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        maxSessions: 2,
      );
      await server.start();
      addTearDown(server.stop);

      // Concurrent initialize burst must never exceed maxSessions.
      final results = await Future.wait(
        List<Future<({int status, String? sid})>>.generate(6, (i) async {
          final res = await sendRaw(
            server.boundPort,
            headers: {
              'content-type': 'application/json',
              'accept': 'application/json, text/event-stream',
            },
            body: initBody(i + 1),
          );
          await res.drain<void>();
          return (
            status: res.statusCode,
            sid: res.headers.value('mcp-session-id'),
          );
        }),
      );
      for (final result in results) {
        expect(
          result.status == 200 || result.status == 503,
          isTrue,
          reason: 'unexpected status ${result.status}',
        );
      }
      final createdSids = results
          .where((r) => r.status == 200)
          .map((r) => r.sid!)
          .toList();
      expect(createdSids, isNotEmpty);
      expect(server.debugActiveSessionCount, lessThanOrEqualTo(2));
      expect(server.debugActiveSessionCount, greaterThanOrEqualTo(1));

      // Malformed initialize must return 400 without evicting existing sessions
      // or leaking reserved slots.
      final countBefore = server.debugActiveSessionCount;
      final badInit = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: <String, Object?>{
          'jsonrpc': '2.0',
          'id': 99,
          'method': 'initialize',
          'params': <String, Object?>{},
        },
      );
      final badInitBody = await utf8.decoder.bind(badInit).join();
      expect(badInit.statusCode, 400);
      expect(badInitBody, isNot(contains('package:')));
      expect(server.debugActiveSessionCount, countBefore);

      // DELETE cleans up all surviving sessions; subsequent ping & DELETE -> 404.
      for (final sid in createdSids) {
        final del = await sendRaw(
          server.boundPort,
          method: 'DELETE',
          headers: {
            'mcp-session-id': sid,
            'mcp-protocol-version': '2025-06-18',
          },
        );
        await del.drain<void>();
        expect(del.statusCode == 200 || del.statusCode == 404, isTrue);

        final afterDel = await sendRaw(
          server.boundPort,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json, text/event-stream',
            'mcp-session-id': sid,
            'mcp-protocol-version': '2025-06-18',
          },
          body: {'jsonrpc': '2.0', 'id': 100, 'method': 'ping'},
        );
        await afterDel.drain<void>();
        expect(afterDel.statusCode, 404);
      }
      expect(server.debugActiveSessionCount, 0);
    });

    test('returns 405/400/404 for protocol errors and keeps GET SSE alive past bodyReadTimeout', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: false,
        bodyReadTimeout: const Duration(milliseconds: 50),
      );
      await server.start();
      addTearDown(server.stop);

      final putRes = await sendRaw(
        server.boundPort,
        method: 'PUT',
        headers: {'content-type': 'application/json'},
        body: <String, Object?>{},
      );
      await putRes.drain<void>();
      expect(putRes.statusCode, 405);
      expect(putRes.headers.value('allow'), contains('POST'));

      for (final payload in <String>[
        'null',
        '[]',
        '{"jsonrpc":"2.0","id":1,"method":"ping"}',
      ]) {
        final res = await sendRaw(
          server.boundPort,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json, text/event-stream',
          },
          body: utf8.encode(payload),
        );
        await res.drain<void>();
        expect(res.statusCode, 400, reason: 'payload $payload');
      }

      final unknownSession = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': 'does-not-exist',
          'mcp-protocol-version': '2025-06-18',
        },
        body: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
      );
      await unknownSession.drain<void>();
      expect(unknownSession.statusCode, 404);

      // SSE POST initialize returns text/event-stream with Mcp-Session-Id.
      final initRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: initBody(),
      );
      final initText = await utf8.decoder.bind(initRes).join();
      expect(initRes.statusCode, 200);
      expect(initRes.headers.contentType?.mimeType, 'text/event-stream');
      expect(initText, contains('data:'));
      final sid = initRes.headers.value('mcp-session-id')!;

      // GET SSE must not be aborted by the 50ms bodyReadTimeout.
      final sseClient = HttpClient();
      addTearDown(() => sseClient.close(force: true));
      final sseReq = await sseClient.getUrl(
        Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
      );
      sseReq.headers
        ..set('accept', 'text/event-stream')
        ..set('mcp-session-id', sid)
        ..set('mcp-protocol-version', '2025-06-18');
      final sseResFuture = sseReq.close();
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final delRes = await sendRaw(
        server.boundPort,
        method: 'DELETE',
        headers: {'mcp-session-id': sid, 'mcp-protocol-version': '2025-06-18'},
      );
      await delRes.drain<void>();
      expect(delRes.statusCode, 200);

      final sseRes = await sseResFuture.timeout(const Duration(seconds: 2));
      await sseRes.drain<void>();
      expect(sseRes.statusCode, 200);

      // stop() with an open GET SSE connection returns promptly without hanging.
      final init2 = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: initBody(2),
      );
      await init2.drain<void>();
      final sid2 = init2.headers.value('mcp-session-id')!;
      final openReq = await sseClient.getUrl(
        Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
      );
      openReq.headers
        ..set('accept', 'text/event-stream')
        ..set('mcp-session-id', sid2)
        ..set('mcp-protocol-version', '2025-06-18');
      unawaited(openReq.close().then<void>((_) {}, onError: (Object _) {}));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await server.stop().timeout(const Duration(seconds: 2));
      expect(server.running, isFalse);
    });

    test('handles MCP 2026-07-28 stateless requests with CORS and rejects stateless GET/DELETE with 405', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
        allowedOrigins: const {'http://localhost:3000'},
      );
      await server.start();
      addTearDown(server.stop);

      final discoverRes = await sendRaw(
        server.boundPort,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'origin': 'http://localhost:3000',
          'mcp-protocol-version': '2026-07-28',
          'mcp-method': 'server/discover',
        },
        body: <String, Object?>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'server/discover',
          'params': <String, Object?>{
            '_meta': <String, Object?>{
              'io.modelcontextprotocol/protocolVersion': '2026-07-28',
              'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
            },
          },
        },
      );
      final discoverBody = await utf8.decoder.bind(discoverRes).join();
      expect(discoverRes.statusCode, 200, reason: discoverBody);
      expect(
        discoverRes.headers.value('access-control-allow-origin'),
        'http://localhost:3000',
      );
      expect(server.debugActiveSessionCount, 0);

      for (final method in const ['GET', 'DELETE']) {
        final res = await sendRaw(
          server.boundPort,
          method: method,
          headers: {
            'mcp-protocol-version': '2026-07-28',
            'accept': 'text/event-stream',
          },
        );
        await res.drain<void>();
        expect(res.statusCode, 405, reason: 'stateless $method');
      }
    });

    test('queued stop does not kill a newer start and restart awaits previous stop', () async {
      final server = GcmMcpServer(
        systemService: SystemService(bridge: FakeContainerBridge()),
        containerService: ContainerService(bridge: FakeContainerBridge()),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);

      final s1 = server.stop();
      final s2 = server.stop();
      final restarted = server.start();
      await Future.wait(<Future<void>>[s1, s2, restarted]);
      expect(server.running, isTrue);

      final res = await sendRaw(
        server.boundPort,
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
        },
        body: const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'initialize',
          'params': <String, Object?>{
            'protocolVersion': '2025-03-26',
            'capabilities': <String, Object?>{},
            'clientInfo': <String, Object?>{
              'name': 'restart-test',
              'version': '1.0',
            },
          },
        },
      );
      await res.drain<void>();
      expect(res.statusCode, 200);
    });
  });
}

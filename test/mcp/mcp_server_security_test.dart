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
}

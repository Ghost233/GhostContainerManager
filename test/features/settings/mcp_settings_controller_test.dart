import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  test('端口冲突保留原 HTTP MCP 端点，改用空闲端口后旧端点关闭', () async {
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final mcp = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
    )..port = 0;
    addTearDown(() async {
      await mcp.setEnabled(false);
      mcp.dispose();
    });
    await mcp.sync();
    final oldPort = mcp.boundPort!;
    final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final newPort = occupied.port;
    var occupiedClosed = false;
    addTearDown(() async {
      if (!occupiedClosed) await occupied.close();
    });
    expect([oldPort, newPort], isNot(contains(35731)));

    Future<void> expectCatalog(int port) async {
      final client = McpClient(
        const Implementation(name: 'settings-port-test', version: '1'),
        options: McpClientOptions(protocolVersion: '2025-06-18'),
      );
      try {
        await client.connect(
          StreamableHttpClientTransport(
            Uri.parse('http://127.0.0.1:$port/mcp'),
          ),
        );
        final response = await client.callTool(
          CallToolRequest(name: 'gcm_help', arguments: {'domain': 'system'}),
        );
        expect(response.isError, isNot(true));
      } finally {
        await client.close();
      }
    }

    await expectCatalog(oldPort);
    await mcp.setPort(newPort);
    expect(mcp.lastError, contains('启动失败'));
    await expectCatalog(oldPort);
    expect(mcp.boundPort, oldPort);

    await occupied.close();
    occupiedClosed = true;
    await Future.wait([mcp.setPort(newPort), mcp.setPort(newPort)]);
    expect(mcp.lastError, isNull);
    expect(mcp.boundPort, newPort);
    await expectCatalog(newPort);
    await expectLater(
      Socket.connect('127.0.0.1', oldPort),
      throwsA(isA<SocketException>()),
    );
    await mcp.setEnabled(false);
    await expectLater(
      Socket.connect('127.0.0.1', newPort),
      throwsA(isA<SocketException>()),
    );
  });
}

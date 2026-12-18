import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/services/app_constants.dart';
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

  test('持久化 enabled/port、写删 mcp-endpoint.json（校验 pid）与 onMutation', () async {
    final tempDir = await Directory.systemTemp.createTemp('gcm-mcp-ctrl-');
    addTearDown(() => tempDir.delete(recursive: true));
    final settingsFile = File('${tempDir.path}/mcp-settings.json');
    final endpointFile = File('${tempDir.path}/mcp-endpoint.json');

    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final mutations = <String>[];

    // 先占住一个端口测试初始绑定失败后，改端口自动重试绑定
    final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final busyPort = occupied.port;
    addTearDown(() async {
      await occupied.close();
    });

    final mcp = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      settingsFile: settingsFile,
      endpointFile: endpointFile,
      onMutation: mutations.add,
    )..port = busyPort;
    addTearDown(() async {
      await mcp.setEnabled(false);
      mcp.dispose();
    });

    await mcp.sync();
    expect(mcp.running, isFalse);
    expect(mcp.lastError, contains('启动失败'));
    expect(endpointFile.existsSync(), isFalse);

    // 找一个空闲端口并 setPort：应自动重试绑定并写 endpointFile 与 settingsFile
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final freePort = probe.port;
    await probe.close();

    await mcp.setPort(freePort);
    expect(mcp.lastError, isNull);
    expect(mcp.running, isTrue);
    expect(mcp.boundPort, freePort);

    final savedSettings =
        jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
    expect(savedSettings['enabled'], isTrue);
    expect(savedSettings['port'], freePort);

    final endpointData =
        jsonDecode(endpointFile.readAsStringSync()) as Map<String, dynamic>;
    expect(endpointData['url'], 'http://127.0.0.1:$freePort/mcp');
    expect(endpointData['port'], freePort);
    expect(endpointData['pid'], pid);
    expect(endpointData['version'], gcmAppVersion);

    // 触发一次写工具，验证 onMutation
    final client = McpClient(
      const Implementation(name: 'ctrl-mutation-test', version: '1'),
      options: McpClientOptions(protocolVersion: '2025-06-18'),
    );
    await client.connect(
      StreamableHttpClientTransport(Uri.parse(endpointData['url'] as String)),
    );
    addTearDown(client.close);
    await client.callTool(
      CallToolRequest(
        name: 'gcm_call',
        arguments: {
          'tool': 'container_create',
          'arguments': {'image': 'alpine:latest', 'name': 'ctrl-test'},
        },
      ),
    );
    expect(mutations, ['container']);

    // 如果 endpointFile 属于其他 pid，stop() 不应删除它
    endpointFile.writeAsStringSync(
      jsonEncode({
        'url': 'http://127.0.0.1:$freePort/mcp',
        'port': freePort,
        'pid': pid + 99999,
        'version': gcmAppVersion,
      }),
    );
    await mcp.setEnabled(false);
    expect(endpointFile.existsSync(), isTrue);

    // 新建控制器从 settingsFile 恢复 enabled=false 与 port=freePort
    final reloaded = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      settingsFile: settingsFile,
      endpointFile: endpointFile,
    );
    addTearDown(reloaded.dispose);
    expect(reloaded.enabled, isFalse);
    expect(reloaded.port, freePort);

    // 恢复为当前 pid，重新启动后再 stop() 应删除 endpointFile
    await reloaded.setEnabled(true);
    expect(reloaded.running, isTrue);
    final reloadedEndpoint =
        jsonDecode(endpointFile.readAsStringSync()) as Map<String, dynamic>;
    expect(reloadedEndpoint['pid'], pid);
    await reloaded.setEnabled(false);
    expect(endpointFile.existsSync(), isFalse);
  });
}

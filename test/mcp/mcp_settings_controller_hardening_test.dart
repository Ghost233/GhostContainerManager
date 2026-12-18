import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

void main() {
  test('setEnabled 保存设置失败时回滚 enabled、写入 lastError、通知监听者且不调用 sync', () async {
    final tempDir = await Directory.systemTemp.createTemp('gcm-mcp-persist-');
    addTearDown(() => tempDir.delete(recursive: true));
    // Non-empty directory at settingsFile path makes renameSync fail.
    final blockingDir = Directory('${tempDir.path}/mcp-settings.json')
      ..createSync();
    File('${blockingDir.path}/keep').writeAsStringSync('x');

    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final controller = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      settingsFile: File(blockingDir.path),
      endpointFile: File('${tempDir.path}/mcp-endpoint.json'),
    )..enabled = false;
    addTearDown(controller.dispose);

    var notifications = 0;
    controller.addListener(() => notifications++);

    await controller.setEnabled(true);
    expect(controller.enabled, isFalse);
    expect(controller.running, isFalse);
    expect(controller.lastError, contains('保存设置失败'));
    expect(notifications, 1);

    // No stray .tmp.* files left behind when renameSync fails.
    final leftovers = tempDir
        .listSync()
        .where((entity) => entity.path.contains('.tmp.'))
        .toList();
    expect(leftovers, isEmpty);
  });

  test('setPort 拒绝超出 1..65535 的端口并保留当前端口', () async {
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final controller = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
    );
    addTearDown(controller.dispose);

    var notifications = 0;
    controller.addListener(() => notifications++);

    for (final invalid in const [-1, 0, 65536]) {
      await controller.setPort(invalid);
      expect(controller.port, 35731);
      expect(controller.lastError, contains('端口无效'));
    }
    expect(notifications, 3);
  });

  test('_writeEndpointFile 抛错时仍关闭旧 server 并清理临时文件', () async {
    final tempDir = await Directory.systemTemp.createTemp('gcm-mcp-ep-fail-');
    addTearDown(() => tempDir.delete(recursive: true));
    final endpointPath = '${tempDir.path}/mcp-endpoint.json';

    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final controller = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      settingsFile: File('${tempDir.path}/mcp-settings.json'),
      endpointFile: File(endpointPath),
    )..port = 0;
    addTearDown(() async {
      if (Directory(endpointPath).existsSync()) {
        Directory(endpointPath).deleteSync(recursive: true);
      }
      await controller.setEnabled(false);
      controller.dispose();
    });

    await controller.sync();
    final oldPort = controller.boundPort!;

    // Replace endpointFile with a non-empty directory so renameSync fails on restart.
    File(endpointPath).deleteSync();
    final blockingDir = Directory(endpointPath)..createSync();
    File('${blockingDir.path}/keep').writeAsStringSync('x');

    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final newPort = probe.port;
    await probe.close();

    await controller.setPort(newPort);
    expect(controller.boundPort, newPort);
    expect(controller.lastError, isNotNull);

    // Previous server must have been stopped despite endpoint write failure.
    await expectLater(
      Socket.connect('127.0.0.1', oldPort),
      throwsA(isA<SocketException>()),
    );

    final leftovers = tempDir
        .listSync()
        .where((entity) => entity.path.contains('.tmp.'))
        .toList();
    expect(leftovers, isEmpty);
  });
}

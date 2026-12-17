import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/features/system/runtime_page.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/registry_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

class _FakeRegistryService implements RegistryService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  RegistryStatus current = const RegistryStatus(
    running: false,
    port: 5056,
    containerId: 'gcm-registry',
    diskBytes: 2048,
  );
  int statusCalls = 0;
  int startCalls = 0;
  int stopCalls = 0;
  Object? statusError;
  Object? startError;
  Object? stopError;
  Completer<RegistryStatus>? pendingStart;

  @override
  Future<RegistryStatus> status({int? port}) async {
    statusCalls++;
    if (statusError case final error?) throw error;
    return current;
  }

  @override
  Future<RegistryStatus> start({
    int port = 5056,
    Stream<void>? cancellation,
    void Function(RegistryProgress progress)? onProgress,
  }) async {
    startCalls++;
    if (pendingStart case final completer?) {
      onProgress?.call(const RegistryProgress(message: 'Pulling registry:2'));
      return completer.future;
    }
    if (startError case final error?) throw error;
    current = RegistryStatus(
      running: true,
      port: port,
      containerId: 'gcm-registry',
      diskBytes: current.diskBytes,
    );
    return current;
  }

  @override
  Future<RegistryStatus> stop() async {
    stopCalls++;
    if (stopError case final error?) throw error;
    current = RegistryStatus(
      running: false,
      port: current.port,
      containerId: 'gcm-registry',
      diskBytes: current.diskBytes,
    );
    return current;
  }
}

Future<(ReadinessController, FakeContainerBridge)> _pumpPage(
  WidgetTester tester,
  FakeContainerBridge fake, {
  bool withSystem = false,
  RegistryService? registry,
}) async {
  final system = SystemService(bridge: fake);
  final controller = ReadinessController(systemService: system, bridge: fake);
  await controller.refresh();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: RuntimePage(
          controller: controller,
          system: withSystem ? system : null,
          registry: registry,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (controller, fake);
}

void main() {
  testWidgets('Docker status, path and resource counts', (tester) async {
    await _pumpPage(tester, FakeContainerBridge());
    expect(find.text('Docker 端点已连接'), findsOneWidget);
    expect(find.text('CLI 29.8.2 / Engine 28.1.0'), findsOneWidget);
    expect(find.text('/opt/homebrew/bin/docker'), findsOneWidget);
    expect(find.textContaining('容器 1 运行中 / 2 共'), findsOneWidget);
  });
  testWidgets('Disconnected endpoint rechecks without engine startup', (
    tester,
  ) async {
    final (controller, fake) = await _pumpPage(
      tester,
      FakeContainerBridge()
        ..statusResult = const BridgeCommandResult(
          exitCode: 1,
          stdout: '',
          stderr: 'Cannot connect',
        ),
    );
    expect(find.text('Docker 端点未就绪'), findsOneWidget);
    await tester.tap(find.text('重新检查连接'));
    await tester.pumpAndSettle();
    expect(controller.readiness!.ready, isFalse);
    expect(fake.calls.where((c) => c.startsWith('systemStart')), isEmpty);
  });
  testWidgets('No kernel probe or installation', (tester) async {
    final (_, fake) = await _pumpPage(tester, FakeContainerBridge());
    expect(find.text('Docker 端点已连接'), findsOneWidget);
    expect(fake.calls.where((c) => c.startsWith('kernel')), isEmpty);
  });
  testWidgets('External engine recovery is visible after refresh', (
    tester,
  ) async {
    final fake = FakeContainerBridge();
    final available = fake.statusResult;
    fake.statusResult = const BridgeCommandResult(
      exitCode: 1,
      stdout: '',
      stderr: 'offline',
    );
    final (controller, _) = await _pumpPage(tester, fake);
    fake.statusResult = available;
    await tester.tap(find.text('重新检查连接'));
    await tester.pumpAndSettle();
    expect(controller.readiness!.ready, isTrue);
  });
  testWidgets('Engine lifecycle remains external', (tester) async {
    final (_, fake) = await _pumpPage(tester, FakeContainerBridge());
    expect(find.textContaining('引擎启停'), findsOneWidget);
    expect(find.text('停止运行时'), findsNothing);
    expect(find.byKey(const Key('runtime-engine-card')), findsNothing);
    expect(find.byKey(const Key('runtime-disk-usage-card')), findsNothing);
    expect(find.byKey(const Key('runtime-registry-card')), findsNothing);
    expect(fake.calls, isNot(contains('systemStop')));
  });

  testWidgets('Shows context, Compose version, engine info, and disk usage', (
    tester,
  ) async {
    final fake = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            '{"Name":"orbstack","OperatingSystem":"OrbStack","Architecture":"aarch64",'
            '"KernelVersion":"6.8.0","NCPU":8,"MemTotal":8589934592,"Driver":"overlayfs",'
            '"DockerRootDir":"/var/lib/docker","ContainersRunning":2,"Containers":4,"Images":5}',
        stderr: '',
      )
      ..contextShowResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'orbstack\n',
        stderr: '',
      )
      ..composeVersionResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"version":"v2.34.1"}',
        stderr: '',
      )
      ..diskUsageResult = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            '[{"Type":"Images","TotalCount":"5","Active":"2","Size":"1KiB","Reclaimable":"512B (50%)"},'
            '{"Type":"Containers","TotalCount":"4","Active":"2","Size":"2KiB","Reclaimable":"1KiB (50%)"},'
            '{"Type":"Local Volumes","TotalCount":"1","Active":"1","Size":"4KiB","Reclaimable":"0B"},'
            '{"Type":"Build Cache","TotalCount":"3","Active":"0","Size":"512B","Reclaimable":"512B (100%)"}]',
        stderr: '',
      );
    await _pumpPage(tester, fake, withSystem: true);

    expect(find.byKey(const Key('runtime-engine-card')), findsOneWidget);
    expect(find.text('orbstack'), findsNWidgets(2));
    expect(find.text('v2.34.1'), findsOneWidget);
    expect(find.text('OrbStack · aarch64'), findsOneWidget);
    expect(find.text('8 核'), findsOneWidget);
    expect(find.text('8.0 GB'), findsOneWidget);
    expect(find.text('overlayfs'), findsOneWidget);

    expect(find.byKey(const Key('runtime-disk-usage-card')), findsOneWidget);
    expect(find.text('7.5 KB'), findsOneWidget);
    expect(
      find.text('2.0 KB'),
      findsNWidgets(2),
    ); // Containers size & total reclaimable

    final beforeDf = fake.calls.where((c) => c == 'systemDiskUsage').length;
    await tester.ensureVisible(
      find.byKey(const Key('runtime-disk-usage-refresh')),
    );
    await tester.tap(find.byKey(const Key('runtime-disk-usage-refresh')));
    await tester.pumpAndSettle();
    expect(
      fake.calls.where((c) => c == 'systemDiskUsage').length,
      beforeDf + 1,
    );
  });

  testWidgets('Disk usage failure surfaces error without hiding engine info', (
    tester,
  ) async {
    final fake = FakeContainerBridge()
      ..diskUsageResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'permission denied',
      );
    await _pumpPage(tester, fake, withSystem: true);

    expect(find.text('default'), findsOneWidget);
    expect(find.textContaining('权限不足'), findsOneWidget);
  });

  testWidgets('Local registry start/stop with cancel-autofocus confirmation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final registry = _FakeRegistryService();
    await _pumpPage(tester, FakeContainerBridge(), registry: registry);

    expect(find.byKey(const Key('runtime-registry-card')), findsOneWidget);
    expect(find.text('已停止'), findsOneWidget);
    expect(find.text('127.0.0.1:5056'), findsOneWidget);
    expect(find.text('2.0 KB'), findsOneWidget);

    await tester.tap(find.byKey(const Key('runtime-registry-start')));
    await tester.pumpAndSettle();
    expect(registry.startCalls, 1);
    expect(find.text('运行中'), findsOneWidget);

    // 打开停止确认弹窗并验证「取消」拥有 autofocus。
    await tester.tap(find.byKey(const Key('runtime-registry-stop')));
    await tester.pumpAndSettle();
    final cancelButton = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '取消'),
    );
    expect(cancelButton.autofocus, isTrue);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(registry.stopCalls, 0);
    expect(find.text('运行中'), findsOneWidget);

    // 再次点击并确认停止。
    await tester.tap(find.byKey(const Key('runtime-registry-stop')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '停止'));
    await tester.pumpAndSettle();
    expect(registry.stopCalls, 1);
    expect(find.text('已停止'), findsOneWidget);

    // 启动失败时展示错误。
    registry.startError = const GcmException(
      GcmErrorCode.conflict,
      '端口已被占用',
      hint: '请释放 5056 端口后重试',
    );
    await tester.tap(find.byKey(const Key('runtime-registry-start')));
    await tester.pumpAndSettle();
    expect(find.text('端口已被占用\n请释放 5056 端口后重试'), findsOneWidget);
  });

  testWidgets('Disconnected runtime skips extra calls until recovery', (
    tester,
  ) async {
    final fake = FakeContainerBridge();
    final ok = fake.statusResult;
    fake.statusResult = const BridgeCommandResult(
      exitCode: 1,
      stdout: '',
      stderr: 'offline',
    );
    final registry = _FakeRegistryService();
    await _pumpPage(tester, fake, withSystem: true, registry: registry);

    expect(fake.calls.where((c) => c == 'systemDiskUsage'), isEmpty);
    expect(registry.statusCalls, 0);

    fake.statusResult = ok;
    await tester.tap(find.text('重新检查连接'));
    await tester.pumpAndSettle();
    expect(fake.calls.where((c) => c == 'systemDiskUsage'), isNotEmpty);
    expect(registry.statusCalls, 1);
  });
}

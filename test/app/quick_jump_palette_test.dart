import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/app/placeholders.dart';
import 'package:ghost_container_manager/app/quick_jump_palette.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/container_models.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/ui/colors.dart';

const _pages = <QuickJumpPageEntry>[
  QuickJumpPageEntry(
    id: 'containers',
    label: '容器',
    icon: Icons.inventory_2_outlined,
    keywords: ['docker', 'ps'],
  ),
  QuickJumpPageEntry(
    id: 'directories',
    label: '管理目录',
    icon: Icons.folder_outlined,
    keywords: ['workspace', 'project'],
  ),
  QuickJumpPageEntry(
    id: 'kubernetes',
    label: 'Kubernetes',
    icon: Icons.account_tree_outlined,
    keywords: ['k8s', 'pod'],
  ),
  QuickJumpPageEntry(
    id: 'settings',
    label: '设置',
    icon: Icons.settings_outlined,
    keywords: ['config'],
  ),
];

ContainerSnapshotInfo _container(
  String id, {
  String image = 'nginx:latest',
  ContainerState state = ContainerState.running,
}) => ContainerSnapshotInfo(
  id: id,
  image: image,
  state: state,
  labels: const {},
  networks: const [],
  createdAt: null,
  startedAt: null,
  initCommand: '',
  initArguments: const [],
  environment: const [],
  publishedPorts: const [],
  stopSignal: 'SIGTERM',
  rawConfiguration: const {},
);

Future<QuickJumpTarget?> _openAndCapture(
  WidgetTester tester, {
  List<ContainerSnapshotInfo> initialContainers = const [],
  Future<List<String>> Function()? loadDirectories,
  Future<List<ContainerSnapshotInfo>> Function()? loadContainers,
  required Future<void> Function() interact,
}) async {
  QuickJumpTarget? result;
  var completed = false;
  await tester.pumpWidget(
    MaterialApp(
      theme: GcmColors.desktopTheme(Brightness.light, null),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              result = await showQuickJumpPalette(
                context,
                pages: _pages,
                currentPageId: 'containers',
                initialContainers: initialContainers,
                loadDirectories: loadDirectories,
                loadContainers: loadContainers,
              );
              completed = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('quick-jump-dialog')), findsOneWidget);
  await interact();
  expect(completed, isTrue);
  expect(find.byKey(const Key('quick-jump-dialog')), findsNothing);
  return result;
}

void main() {
  testWidgets('supports arrow navigation and Enter selection for pages', (
    tester,
  ) async {
    final result = await _openAndCapture(
      tester,
      interact: () async {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
      },
    );
    expect(result, isA<QuickJumpRouteTarget>());
    expect((result! as QuickJumpRouteTarget).routeId, 'kubernetes');
  });

  testWidgets('ignores ArrowDown and Enter while IME composing is active', (
    tester,
  ) async {
    final result = await _openAndCapture(
      tester,
      interact: () async {
        // 'o' matches all 4 pages via keywords (docker/workspace/pod/config).
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'o',
            selection: TextSelection.collapsed(offset: 1),
            composing: TextRange(start: 0, end: 1),
          ),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        // Dialog remains open because IME composition is active.
        expect(find.byKey(const Key('quick-jump-dialog')), findsOneWidget);

        // Once composition finishes, Enter selects the original first item
        // ('containers'), proving ArrowDown was also ignored while composing.
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'o',
            selection: TextSelection.collapsed(offset: 1),
          ),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
      },
    );
    expect(result, isA<QuickJumpRouteTarget>());
    expect((result! as QuickJumpRouteTarget).routeId, 'containers');
  });

  testWidgets('filters by keyword and closes on Escape without selecting', (
    tester,
  ) async {
    final result = await _openAndCapture(
      tester,
      interact: () async {
        await tester.enterText(
          find.byKey(const Key('quick-jump-input')),
          'k8s',
        );
        await tester.pump();
        expect(
          find.byKey(const Key('quick-jump-item-route-kubernetes')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick-jump-item-route-settings')),
          findsNothing,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      },
    );
    expect(result, isNull);
  });

  testWidgets('lazy-loads directories and running containers only', (
    tester,
  ) async {
    final dirs = Completer<List<String>>();
    final containers = Completer<List<ContainerSnapshotInfo>>();
    final result = await _openAndCapture(
      tester,
      loadDirectories: () => dirs.future,
      loadContainers: () => containers.future,
      interact: () async {
        expect(find.text('正在加载目录与运行中容器…'), findsOneWidget);
        dirs.complete(['/workspace/alpha-app', '/workspace/beta-app']);
        containers.complete([
          _container('web-live', state: ContainerState.running),
          _container('web-stopped', state: ContainerState.stopped),
        ]);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('quick-jump-item-container-web-live')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick-jump-item-container-web-stopped')),
          findsNothing,
        );
        expect(
          find.byKey(
            const Key('quick-jump-item-directory-/workspace/alpha-app'),
          ),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const Key('quick-jump-input')),
          'alpha',
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
      },
    );
    expect(result, isA<QuickJumpDirectoryTarget>());
    expect((result! as QuickJumpDirectoryTarget).path, '/workspace/alpha-app');
  });

  testWidgets('falls back gracefully when lazy loaders fail', (tester) async {
    final result = await _openAndCapture(
      tester,
      initialContainers: [_container('cached-api', image: 'api:v1')],
      loadDirectories: () async => throw StateError('disk unavailable'),
      loadContainers: () async => throw StateError('daemon unavailable'),
      interact: () async {
        expect(find.text('目录与运行中容器未能加载，仅显示页面'), findsOneWidget);
        expect(
          find.byKey(const Key('quick-jump-item-container-cached-api')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('quick-jump-item-container-cached-api')),
        );
        await tester.pumpAndSettle();
      },
    );
    expect(result, isA<QuickJumpContainerTarget>());
    expect((result! as QuickJumpContainerTarget).id, 'cached-api');
  });

  testWidgets('renders cleanly at narrow width and 200% text scale', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 480);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final result = await _openAndCapture(
      tester,
      initialContainers: [_container('very-long-running-container-name')],
      loadDirectories: () async => ['/workspace/很长的中文项目目录名称用于验证缩放/service'],
      interact: () async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
      },
    );
    expect(result, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PlaceholderSectionPage renders not-ready fallback only', (
    tester,
  ) async {
    final bridge = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'connection refused',
      );
    final controller = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    await controller.refresh();
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: GcmColors.desktopTheme(Brightness.light, null),
        home: Scaffold(
          body: PlaceholderSectionPage(
            title: '镜像',
            controller: controller,
            onOpenRuntime: () => opened = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);
    expect(find.byIcon(Icons.inbox_outlined), findsNothing);
    expect(find.text('运行时未就绪，镜像暂不可用'), findsOneWidget);
    expect(find.text('检查连接'), findsOneWidget);
    await tester.tap(find.text('打开引导检查'));
    expect(opened, isTrue);
  });
}

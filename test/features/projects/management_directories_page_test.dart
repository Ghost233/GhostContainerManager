import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/features/projects/management_directories_page.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/ui/desktop_layout.dart';

void main() {
  testWidgets('同名目录可按父路径用键盘选中，返回保留搜索和焦点', (tester) async {
    await tester.binding.setSurfaceSize(const Size(640, 690));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final data = Directory.systemTemp.createTempSync('gcm-directory-details-');
    addTearDown(() => data.deleteSync(recursive: true));
    final registry = DirectoryRegistry(File('${data.path}/directory.json'));
    final first = Directory('${data.path}/短期联调分支/checkout');
    final second = Directory('${data.path}/长期回归验证分支/checkout');
    await tester.runAsync(() async {
      first.createSync(recursive: true);
      second.createSync(recursive: true);
      await registry.registerContainer(first.path, '1' * 64);
      await registry.registerContainer(second.path, '2' * 64);
    });
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    final service = ProjectService(
      cli: BridgeProjectCli(bridge),
      containerService: containers,
      imageService: ImageService(bridge: bridge),
      directoryRegistry: registry,
    );
    final layout = DesktopLayout();
    addTearDown(layout.dispose);
    addTearDown(containers.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              service: service,
              layout: layout,
              legacyProjects: const Text('历史项目'),
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('已登记 · 2'));
    });
    await tester.pumpAndSettle();
    final search = find.byType(TextField);
    await tester.enterText(search, '长期回归验证分支');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('概览'), findsOneWidget);
    expect(find.text('依赖'), findsOneWidget);
    expect(find.textContaining('长期回归验证分支'), findsWidgets);
    expect(find.textContaining('短期联调分支'), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(ChoiceChip, '资源'));
      await _waitForVisible(tester, find.text('2' * 64));
    });
    await tester.pumpAndSettle();
    expect(find.text('2' * 64), findsOneWidget);
    expect(find.text('1' * 64), findsNothing);
    await tester.tap(find.text('Docker 登记容器'));
    await tester.pumpAndSettle();
    expect(find.text('2' * 64), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(ChoiceChip, '依赖'));
      await _waitForVisible(tester, find.text('引用与保护'));
    });
    await tester.pump();
    expect(find.text('引用与保护'), findsOneWidget);
    expect(find.textContaining('无法检查'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(ChoiceChip, '资源'));
      await _waitForVisible(tester, find.text('Docker 登记容器'));
    });
    await tester.pumpAndSettle();
    expect(find.text('2' * 64), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).controller!.text, '长期回归验证分支');
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
  });

  testWidgets('登记读取失败与成功空列表分别显示', (tester) async {
    final registry = _UnreadableRegistry();
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    final layout = DesktopLayout();
    addTearDown(containers.dispose);
    addTearDown(layout.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ManagementDirectoriesPage(
            service: ProjectService(
              cli: BridgeProjectCli(bridge),
              containerService: containers,
              imageService: ImageService(bridge: bridge),
              directoryRegistry: registry,
            ),
            layout: layout,
            legacyProjects: const Text('按项目名称管理'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('读取管理目录失败'), findsOneWidget);
    expect(find.text('尚无已登记的管理目录'), findsNothing);
    registry.failed = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('读取管理目录失败'), findsNothing);
    expect(find.text('尚无已登记的管理目录'), findsOneWidget);
  });
}

// Call inside runAsync so registry I/O and Flutter frames can both settle.
Future<void> _waitForVisible(WidgetTester tester, Finder finder) async {
  final elapsed = Stopwatch()..start();
  do {
    await tester.pump();
    if (tester.any(finder)) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  } while (elapsed.elapsed < const Duration(seconds: 4));
  expect(finder, findsWidgets, reason: 'Widget did not appear before timeout');
}

class _UnreadableRegistry extends DirectoryRegistry {
  _UnreadableRegistry() : super(File('/unused-gcm-test-registry'));
  bool failed = true;

  @override
  Future<List<String>> registeredDirectories() async {
    if (failed) throw const FormatException('invalid registry');
    return const [];
  }
}

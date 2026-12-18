import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/features/projects/management_directories_page.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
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

  testWidgets('支持登记管理目录、按需初始化构建/镜像标签、确认移除登记及修复镜像记录字段', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1100, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final data = Directory.systemTemp.createTempSync('gcm-dir-consolidate-');
    addTearDown(() => data.deleteSync(recursive: true));
    final workspace = Directory('${data.path}/myapp')..createSync();
    final registry = DirectoryRegistry(File('${data.path}/directory.json'));
    final audit = ImageDeletionAudit(File('${data.path}/audit.db'));
    addTearDown(audit.close);
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    final images = ImageService(bridge: bridge, deletionAudit: audit);
    final service = ProjectService(
      cli: BridgeProjectCli(bridge),
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
    );
    final layout = DesktopLayout();
    addTearDown(layout.dispose);
    addTearDown(containers.dispose);
    final unregistered = <(String, bool)>[];

    await tester.runAsync(() async {
      final canonical = await registry.canonicalPath(workspace.path);
      audit.record(
        source: ImageDeletionSource.automaticHistory,
        project: canonical,
        reference: 'myapp-go1:latest',
        imageId: 'sha256:${'c' * 64}',
        reason: 'verifiedReplacement',
        result: ImageDeletionResult.tagRemoved,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              service: service,
              layout: layout,
              containerService: containers,
              imageService: images,
              selectDirectory: () async => workspace.path,
              onUnregisterDirectory: (
                path, {
                bool forceUnverifiedLegacy = false,
              }) async => unregistered.add((path, forceUnverifiedLegacy)),
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('尚无已登记的管理目录'));

      // 登记管理目录
      await tester.tap(find.byKey(const Key('register-directory-button')));
      await _waitForVisible(tester, find.text('已登记 · 1'));
      await _waitForVisible(
        tester,
        find.byKey(const Key('overview-init-project-button')),
      );
    });
    await tester.pumpAndSettle();

    // 未创建 ghostcontainer.toml 或 Dockerfile 时，按 W6/Q9 隐藏「构建/镜像」标签。
    expect(find.widgetWithText(ChoiceChip, '构建/镜像'), findsNothing);
    expect(find.widgetWithText(ChoiceChip, '回收'), findsOneWidget);

    // 通过概览初始化项目配置，随后解锁并切换到「构建/镜像」标签。
    await tester.runAsync(() async {
      await tester.ensureVisible(
        find.byKey(const Key('overview-init-project-button')),
      );
      await tester.tap(find.byKey(const Key('overview-init-project-button')));
      await _waitForVisible(tester, find.text('初始化'));
      await tester.tap(find.widgetWithText(FilledButton, '初始化'));
      await _waitForVisible(tester, find.text('项目：myapp'));
    });
    await tester.pumpAndSettle();
    expect(File('${workspace.path}/ghostcontainer.toml').existsSync(), isTrue);
    expect(find.widgetWithText(ChoiceChip, '构建/镜像'), findsOneWidget);
    expect(find.byKey(const Key('directory-build-button')), findsOneWidget);
    expect(
      find.byKey(const Key('directory-failure-log-button')),
      findsOneWidget,
    );

    // 「记录」标签正确读取 imageHistoryRecords 的 result 与 imageId 字段（F11）。
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(ChoiceChip, '记录'));
      await _waitForVisible(tester, find.text('myapp-go1:latest'));
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('仅移除标签 · 自动回收'), findsOneWidget);
    await tester.tap(find.text('myapp-go1:latest'));
    await tester.pumpAndSettle();
    expect(find.text('资源身份：sha256:${'c' * 64}'), findsOneWidget);

    // 「移除登记」弹窗默认聚焦「取消」，取消不执行；确认后调用回调。
    final unregisterBtn = find.byKey(const Key('unregister-directory-button'));
    await tester.ensureVisible(unregisterBtn);
    await tester.tap(unregisterBtn);
    await tester.pumpAndSettle();
    expect(find.text('移除目录登记'), findsOneWidget);
    expect(find.textContaining('不会删除磁盘文件'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(unregistered, isEmpty);

    await tester.tap(unregisterBtn);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '移除登记'));
      await _waitForVisible(tester, find.text('选择管理目录以查看详情'));
      await _waitForVisible(tester, find.text('已登记 · 1'));
    });
    expect(unregistered, hasLength(1));
    expect(unregistered.single.$2, isFalse);
    expect(find.text('强制清除遗留意图并移除'), findsNothing);
  });

  testWidgets('取消目录选择不登记；未提供注销回调时按钮禁用；移除登记仅清元数据且不删磁盘文件', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1100, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final data = Directory.systemTemp.createTempSync('gcm-dir-meta-only-');
    addTearDown(() => data.deleteSync(recursive: true));
    final workspace = Directory('${data.path}/keep-me')..createSync();
    final marker = File('${workspace.path}/README.txt')
      ..writeAsStringSync('do-not-delete');
    final registry = DirectoryRegistry(File('${data.path}/directory.json'));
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

    String? picked;
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              service: service,
              layout: layout,
              selectDirectory: () async => picked,
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('尚无已登记的管理目录'));

      // Cancelling the directory picker leaves the registry untouched.
      await tester.tap(find.byKey(const Key('register-directory-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    });
    expect(find.text('尚无已登记的管理目录'), findsOneWidget);

    // Registering without onUnregisterDirectory renders the unregister button disabled.
    picked = workspace.path;
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('register-directory-button')));
      await _waitForVisible(tester, find.text('已登记 · 1'));
      await _waitForVisible(
        tester,
        find.byKey(const Key('unregister-directory-button')),
      );
    });
    await tester.pump();
    final disabledBtn = tester.widget<ButtonStyleButton>(
      find.byKey(const Key('unregister-directory-button')),
    );
    expect(disabledBtn.onPressed, isNull);

    // Confirming unregister removes only metadata and keeps the directory & file on disk.
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              key: const ValueKey('with-unregister'),
              service: service,
              layout: layout,
              onUnregisterDirectory:
                  (path, {bool forceUnverifiedLegacy = false}) async {
                    await registry.unregisterDirectory(
                      path,
                      forceUnverifiedLegacy: forceUnverifiedLegacy,
                    );
                  },
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('已登记 · 1'));
      await tester.tap(find.text('keep-me'));
      await _waitForVisible(
        tester,
        find.byKey(const Key('unregister-directory-button')),
      );
      await _waitForVisible(
        tester,
        find.byKey(const Key('overview-init-project-button')),
      );
    });
    final unregisterBtn = find.byKey(const Key('unregister-directory-button'));
    await tester.ensureVisible(unregisterBtn);
    await tester.tap(unregisterBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '移除登记'));
      await _waitForVisible(tester, find.text('尚无已登记的管理目录'));
    });
    expect(workspace.existsSync(), isTrue);
    expect(marker.readAsStringSync(), 'do-not-delete');
  });

  testWidgets('onRegisterDirectory 返回规范路径时自动选中该路径', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1100, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final data = Directory.systemTemp.createTempSync('gcm-dir-canonical-');
    addTearDown(() => data.deleteSync(recursive: true));
    final realDir = Directory('${data.path}/real-app')..createSync();
    final aliasLink = Link('${data.path}/alias-app')..createSync(realDir.path);
    final registry = DirectoryRegistry(File('${data.path}/directory.json'));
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

    late String canonical;
    await tester.runAsync(() async {
      canonical = await registry.canonicalPath(realDir.path);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              service: service,
              layout: layout,
              selectDirectory: () async => aliasLink.path,
              onRegisterDirectory: (path) => service.registerDirectory(path),
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('尚无已登记的管理目录'));
      await tester.tap(find.byKey(const Key('register-directory-button')));
      await _waitForVisible(tester, find.byKey(Key('copy-value-$canonical')));
    });
    await tester.pumpAndSettle();
    expect(find.byKey(Key('copy-value-$canonical')), findsOneWidget);
  });

  testWidgets('移除登记遇到旧版未核实创建意图冲突时弹二次确认，取消不重试、确认才传 forceUnverifiedLegacy', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final data = Directory.systemTemp.createTempSync('gcm-dir-legacy-force-');
    addTearDown(() => data.deleteSync(recursive: true));
    final workspace = Directory('${data.path}/legacy-app')..createSync();
    final registry = DirectoryRegistry(File('${data.path}/directory.json'));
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

    final calls = <(String, bool)>[];
    Object? nextError = const GcmException(
      GcmErrorCode.conflict,
      '管理目录仍有未完成的创建意图，请等待完成或恢复后再移除登记。',
      hint: '未完成意图缺少目录身份记录，若确认来自旧版迁移，可传 forceUnverifiedLegacy: true 清除。',
    );

    await tester.runAsync(() async {
      final canonical = await registry.canonicalPath(workspace.path);
      final identity = (await registry.directoryIdentity(canonical))!;
      await registry.registerImageHistoryDirectory(canonical, identity);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              service: service,
              layout: layout,
              onUnregisterDirectory:
                  (path, {bool forceUnverifiedLegacy = false}) async {
                    calls.add((path, forceUnverifiedLegacy));
                    if (!forceUnverifiedLegacy && nextError != null) {
                      throw nextError;
                    }
                    await registry.unregisterDirectory(
                      path,
                      forceUnverifiedLegacy: forceUnverifiedLegacy,
                    );
                  },
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('已登记 · 1'));
      await tester.tap(find.text('legacy-app'));
      await _waitForVisible(
        tester,
        find.byKey(const Key('unregister-directory-button')),
      );
    });
    await tester.pumpAndSettle();

    Future<void> triggerUnregister() async {
      final btn = find.byKey(const Key('unregister-directory-button'));
      await tester.ensureVisible(btn);
      await tester.tap(btn);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '移除登记'));
      await tester.pumpAndSettle();
    }

    // Legacy conflict shows secondary explicit dialog; cancelling does not retry.
    await triggerUnregister();
    expect(calls, hasLength(1));
    expect(calls.single.$2, isFalse);
    expect(find.text('强制清除旧版遗留意图'), findsOneWidget);
    expect(find.textContaining('v1.1.9'), findsOneWidget);
    expect(find.textContaining('不会删除磁盘文件'), findsOneWidget);
    expect(find.textContaining('已核实的未完成意图仍会被阻止'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));

    // Ordinary conflict (without forceUnverifiedLegacy hint) does not offer force-clear.
    nextError = const GcmException(
      GcmErrorCode.conflict,
      '管理目录仍有未完成的创建意图，请等待完成或恢复后再移除登记。',
    );
    await triggerUnregister();
    expect(calls, hasLength(2));
    expect(calls.last.$2, isFalse);
    expect(find.text('强制清除旧版遗留意图'), findsNothing);
    expect(find.textContaining('移除登记失败'), findsOneWidget);

    // Confirming legacy conflict retries with forceUnverifiedLegacy: true.
    nextError = const GcmException(
      GcmErrorCode.conflict,
      '管理目录仍有未完成的创建意图，请等待完成或恢复后再移除登记。',
      hint: '未完成意图缺少目录身份记录，若确认来自旧版迁移，可传 forceUnverifiedLegacy: true 清除。',
    );
    await triggerUnregister();
    expect(find.text('强制清除旧版遗留意图'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '强制清除遗留意图并移除'));
      await _waitForVisible(tester, find.text('尚无已登记的管理目录'));
    });
    expect(calls, hasLength(4));
    expect(calls[2].$2, isFalse);
    expect(calls[3].$2, isTrue);
  });

  testWidgets('旧版项目视图在 IME 组合输入时按 Escape 透传且不返回目录列表', (tester) async {
    final data = Directory.systemTemp.createTempSync('gcm-dir-ime-');
    addTearDown(() => data.deleteSync(recursive: true));
    final registry = DirectoryRegistry(File('${data.path}/directory.json'));
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    final layout = DesktopLayout();
    final legacyController = TextEditingController();
    addTearDown(legacyController.dispose);
    addTearDown(layout.dispose);
    addTearDown(containers.dispose);
    var parentSawEscapeDown = 0;

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Focus(
            onKeyEvent: (_, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape) {
                parentSawEscapeDown++;
              }
              return KeyEventResult.ignored;
            },
            child: Scaffold(
              body: ManagementDirectoriesPage(
                service: ProjectService(
                  cli: BridgeProjectCli(bridge),
                  containerService: containers,
                  imageService: ImageService(bridge: bridge),
                  directoryRegistry: registry,
                ),
                layout: layout,
                legacyProjects: TextField(
                  controller: legacyController,
                  autofocus: true,
                ),
              ),
            ),
          ),
        ),
      );
      await _waitForVisible(tester, find.text('尚无已登记的管理目录'));
    });
    await tester.pumpAndSettle();

    await tester.tap(find.text('按项目名称管理…'));
    await tester.pumpAndSettle();
    expect(find.text('返回管理目录'), findsOneWidget);
    await tester.tap(find.byType(TextField));
    await tester.pump();

    legacyController.value = const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(parentSawEscapeDown, 1);
    expect(find.text('返回管理目录'), findsOneWidget);

    legacyController.value = const TextEditingValue(
      text: '你',
      selection: TextSelection.collapsed(offset: 1),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(parentSawEscapeDown, 1);
    expect(find.text('返回管理目录'), findsNothing);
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

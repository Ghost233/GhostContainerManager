import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/app_constants.dart';
import 'package:ghost_container_manager/app/menu_bar_controller.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/features/settings/settings_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/mcp/tool_audit.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/ui/colors.dart';
import 'package:ghost_container_manager/ui/components.dart';

class _FakeProjects implements ProjectService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  List<String> directories = const ['/workspace/demo'];
  int revision = 0; // 偶数表示开启
  Object? listError;
  Object? readError;
  Object? writeError;
  Completer<void>? pendingWrite;
  int writeCalls = 0;
  final List<String> probedPaths = <String>[];
  Set<String> failingPaths = const {};

  @override
  Future<List<String>> registeredCleanupDirectories() async {
    if (listError case final error?) throw error;
    return directories;
  }

  @override
  Future<DirectoryCleanupPolicy> readDirectoryCleanupPolicy(String path) async {
    probedPaths.add(path);
    if (failingPaths.contains(path)) {
      throw const GcmException(GcmErrorCode.notFound, '目录不存在');
    }
    if (readError case final error?) throw error;
    return DirectoryCleanupPolicy(
      path: path,
      directoryIdentity: 'fixture',
      workspacePreauthorization: null,
      treePreauthorization: false,
      longTermRetention: false,
      inheritedFrom: null,
      imageHistoryGlobalRevision: revision,
      imageHistoryRevision: 0,
    );
  }

  @override
  Future<void> setImageHistoryGlobalEnabled(bool enabled) async {
    writeCalls++;
    if (pendingWrite case final completer?) await completer.future;
    if (writeError case final error?) throw error;
    if (enabled != revision.isEven) revision++;
  }
}

class _RunningMcpController extends McpSettingsController {
  _RunningMcpController({
    required super.systemService,
    required super.containerService,
  }) : super() {
    enabled = true;
  }

  @override
  bool get running => true;

  @override
  String get endpoint => 'http://127.0.0.1:35731/mcp';
}

McpSettingsController _controller() {
  final bridge = FakeContainerBridge();
  return McpSettingsController(
    systemService: SystemService(bridge: bridge),
    containerService: ContainerService(bridge: bridge),
  );
}

MenuBarController _menuBar({MenuBarChannel? channel}) => MenuBarController(
  containers: ContainerService(bridge: FakeContainerBridge()),
  channel: channel ?? MethodChannelMenuBarChannel(),
);

void main() {
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => null,
        );
  });

  testWidgets('Docker connection settings boundary 1', (tester) async {
    tester.view.physicalSize = const Size(1440, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = FakeContainerBridge();
    final controller = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    var selected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            mcp: _controller(),
            menuBar: _menuBar(),
            readiness: controller,
            selectDirectory: () async {
              selected = true;
              return "/remote/engine";
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(find.text('Docker 连接'), findsOneWidget);
    expect(find.textContaining('DOCKER_HOST'), findsOneWidget);
    expect(find.text('选择目录'), findsNothing);
    expect(selected, isFalse);
  });
  testWidgets('Docker connection settings boundary 2', (tester) async {
    tester.view.physicalSize = const Size(1440, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = FakeContainerBridge();
    final controller = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    var selected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            mcp: _controller(),
            menuBar: _menuBar(),
            readiness: controller,
            selectDirectory: () async {
              selected = true;
              return "/remote/engine";
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(find.text('Docker 连接'), findsOneWidget);
    expect(find.textContaining('DOCKER_HOST'), findsOneWidget);
    expect(find.text('选择目录'), findsNothing);
    expect(selected, isFalse);
    await expectLater(controller.setAppRoot("/host"), completes);
    expect(controller.lastError, isNotNull);
  });
  testWidgets('Docker connection settings boundary 3', (tester) async {
    tester.view.physicalSize = const Size(1440, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = FakeContainerBridge();
    final controller = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    var selected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            mcp: _controller(),
            menuBar: _menuBar(),
            readiness: controller,
            selectDirectory: () async {
              selected = true;
              return "/remote/engine";
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(find.text('Docker 连接'), findsOneWidget);
    expect(find.textContaining('DOCKER_HOST'), findsOneWidget);
    expect(find.text('选择目录'), findsNothing);
    expect(selected, isFalse);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await controller.refresh();
    expect(selected, isFalse);
  });
  testWidgets('Docker connection settings boundary 4', (tester) async {
    tester.view.physicalSize = const Size(1440, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = FakeContainerBridge();
    final controller = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    var selected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            mcp: _controller(),
            menuBar: _menuBar(),
            readiness: controller,
            selectDirectory: () async {
              selected = true;
              throw StateError("unavailable");
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(find.text('Docker 连接'), findsOneWidget);
    expect(find.textContaining('DOCKER_HOST'), findsOneWidget);
    expect(find.text('选择目录'), findsNothing);
    expect(selected, isFalse);
  });
  testWidgets('MCP 区块：开关/端口默认 35731/空最近调用简表', (tester) async {
    final mcp = _controller();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: mcp, menuBar: _menuBar()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('MCP 服务'), findsOneWidget);
    expect(find.byType(SectionCard, skipOffstage: false), findsNWidgets(4));
    for (final title in ['通用', 'MCP 服务', '最近调用', '关于']) {
      expect(
        find.widgetWithText(SectionCard, title, skipOffstage: false),
        findsOneWidget,
      );
    }
    expect(find.text('启用内置 MCP server'), findsOneWidget);
    final switchWidget = tester.widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, '启用内置 MCP server'),
    );
    expect(switchWidget.value, isTrue); // MCP-first 默认开

    final portField = tester.widget<TextField>(find.byType(TextField));
    expect(portField.controller!.text, '35731');

    expect(find.text('最近调用'), findsOneWidget);
    expect(find.text('暂无 MCP 调用记录'), findsOneWidget);
  });

  testWidgets('开关联动真实 server：开启后显示运行中端点，关闭后停用', (tester) async {
    final mcp = _controller()
      ..enabled =
          false // 初始关，避免依赖固定端口
      ..port = 0; // 让系统分配空闲端口
    addTearDown(mcp.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: mcp, menuBar: _menuBar()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已停用'), findsOneWidget);

    await tester.tap(find.widgetWithText(SwitchListTile, '启用内置 MCP server'));
    // 真实 socket 绑定需要真实事件循环与 fakeAsync 微任务交替推进。
    final startDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (!mcp.running &&
        mcp.lastError == null &&
        DateTime.now().isBefore(startDeadline)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(mcp.running, isTrue, reason: mcp.lastError ?? 'no error recorded');
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text(mcp.endpoint), findsOneWidget);
    expect(find.byKey(Key('copy-value-${mcp.endpoint}')), findsOneWidget);

    await tester.tap(find.widgetWithText(SwitchListTile, '启用内置 MCP server'));
    final stopDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (mcp.running &&
        mcp.lastError == null &&
        DateTime.now().isBefore(stopDeadline)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(mcp.running, isFalse);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  });

  testWidgets('非法端口保留键盘输入并就地提示，修正后显示当前端口', (tester) async {
    final mcp = _controller();
    addTearDown(mcp.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: mcp, menuBar: _menuBar()),
        ),
      ),
    );
    final port = find.byType(TextField);
    await tester.ensureVisible(port);
    await tester.enterText(port, '65536');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(port).controller!.text, '65536');
    expect(find.text('请输入 1–65535 之间的端口'), findsOneWidget);
    expect(mcp.port, 35731);

    await tester.enterText(port, '045123');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(port).controller!.text, '45123');
    expect(find.text('请输入 1–65535 之间的端口'), findsNothing);
    expect(mcp.port, 45123);
  });

  testWidgets('通用区块：菜单栏与默认启动页可用，中文语言按规格禁用', (tester) async {
    final methodChannel = const MethodChannel('gcm/menu_bar_settings_test');
    final nativeCalls = <MethodCall>[];
    var nativeVisible = true;
    var nativeStartPage = '容器';
    var failStartPage = false;
    var readBackDefault = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, (call) async {
          nativeCalls.add(call);
          switch (call.method) {
            case 'getPreferences':
              return <String, Object?>{
                'visible': nativeVisible,
                'defaultStartPage': nativeStartPage,
              };
            case 'setVisible':
              nativeVisible =
                  (call.arguments as Map<Object?, Object?>)['visible']! as bool;
            case 'setDefaultStartPage':
              if (failStartPage) {
                throw PlatformException(code: 'writeFailed', message: '拒绝保存');
              }
              nativeStartPage = readBackDefault
                  ? '容器'
                  : (call.arguments as Map<Object?, Object?>)['page']!
                        as String;
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, null),
    );
    final menuBar = _menuBar(
      channel: MethodChannelMenuBarChannel(channel: methodChannel),
    );
    addTearDown(menuBar.dispose);
    await menuBar.initialize();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: _controller(), menuBar: menuBar),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('通用'), findsOneWidget);
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('行为'), findsOneWidget);
    final titleStyle = tester.widget<Text>(find.text('设置')).style;
    expect(
      titleStyle?.fontSize,
      Theme.of(tester.element(find.text('设置'))).textTheme.titleLarge?.fontSize,
    );
    for (final label in ['外观', '行为']) {
      final labelContext = tester.element(find.text(label));
      final labelStyle = tester.widget<Text>(find.text(label)).style;
      expect(
        labelStyle?.fontSize,
        Theme.of(labelContext).textTheme.bodySmall?.fontSize,
      );
      expect(labelStyle?.color, GcmColors.textSecondary(labelContext));
    }
    expect(find.text('显示菜单栏图标'), findsOneWidget);
    expect(find.text('默认启动页'), findsOneWidget);
    expect(find.text('语言'), findsOneWidget);
    expect(find.text('中文'), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-menu-bar-visible')));
    await tester.pump();
    expect(menuBar.visible, isFalse);
    expect(
      nativeCalls.any(
        (call) =>
            call.method == 'setVisible' &&
            (call.arguments as Map<Object?, Object?>)['visible'] == false,
      ),
      isTrue,
    );

    await tester.tap(find.byType(DropdownButton<String>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('镜像').last);
    await tester.pump();
    expect(menuBar.defaultStartPage, '镜像');
    expect(
      nativeCalls.any(
        (call) =>
            call.method == 'setDefaultStartPage' &&
            (call.arguments as Map<Object?, Object?>)['page'] == '镜像',
      ),
      isTrue,
    );

    final picker = find.byType(DropdownButton<String>).first;
    failStartPage = true;
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(Scrollable).last, const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<String>>(picker).value, '镜像');
    expect(find.textContaining('拒绝保存'), findsOneWidget);

    failStartPage = false;
    readBackDefault = true;
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(Scrollable).last, const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<String>>(picker).value, '容器');
    expect(find.textContaining('读回值与请求不一致'), findsOneWidget);

    final language = tester.widget<DropdownButtonFormField<String>>(
      find.byKey(const Key('settings-language')),
    );
    expect(language.onChanged, isNull);
  });

  testWidgets('最近调用简表：有记录时显示工具名/时间/耗时', (tester) async {
    final auditor = McpToolAuditor();
    auditor.record(
      tool: 'container_list',
      startedAt: DateTime(2026, 10, 24, 9, 8, 7),
      succeeded: true,
      duration: const Duration(milliseconds: 42),
    );
    auditor.record(
      tool: 'container_delete',
      startedAt: DateTime(2026, 10, 24, 9, 9, 10),
      succeeded: false,
      duration: const Duration(milliseconds: 5),
    );
    final bridge = FakeContainerBridge();
    final mcp = McpSettingsController(
      systemService: SystemService(bridge: bridge),
      containerService: ContainerService(bridge: bridge),
      auditor: auditor,
    )..enabled = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: mcp, menuBar: _menuBar()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无 MCP 调用记录'), findsNothing);
    expect(find.text('container_delete'), findsOneWidget);
    expect(find.text('container_list'), findsOneWidget);
    expect(find.text('09:09:10'), findsOneWidget);
    expect(find.text('42ms'), findsOneWidget);
    expect(find.text('5ms'), findsOneWidget);
    final successIcon = find.byIcon(Icons.check_circle_outline);
    expect(tester.widget<Icon>(successIcon).color, GcmColors.success);
  });

  testWidgets('窗口关闭行为仅展示只读说明，不提供假开关', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: _controller(), menuBar: _menuBar()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final note = find.byKey(const Key('settings-window-close-note'));
    expect(note, findsOneWidget);
    expect(tester.widget<Text>(note).data, contains('关闭主窗口时会保留在 macOS 菜单栏运行'));
    expect(find.byKey(const Key('settings-global-auto-reclaim')), findsNothing);
    // 仅有「显示菜单栏图标」和「启用内置 MCP server」两个开关。
    expect(find.byType(SwitchListTile, skipOffstage: false), findsNWidgets(2));
  });

  testWidgets('全局 A 级自动回收开关：加载、切换、在飞防重入与错误重试', (tester) async {
    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final projects = _FakeProjects()
      ..readError = const GcmException(GcmErrorCode.internal, '目录不可读');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            mcp: _controller(),
            menuBar: _menuBar(),
            projects: projects,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('目录不可读'), findsOneWidget);
    final toggleFinder = find.byKey(const Key('settings-global-auto-reclaim'));
    expect(tester.widget<SwitchListTile>(toggleFinder).onChanged, isNull);

    projects.readError = null;
    await tester.tap(find.widgetWithText(OutlinedButton, '重试'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggleFinder).value, isTrue);

    // 在飞期间禁用，重复点击不会二次写入。
    final pending = Completer<void>();
    projects.pendingWrite = pending;
    await tester.tap(toggleFinder);
    await tester.pump();
    expect(projects.writeCalls, 1);
    expect(find.text('正在保存回收策略…'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggleFinder).onChanged, isNull);
    await tester.tap(toggleFinder);
    await tester.pump();
    expect(projects.writeCalls, 1);

    pending.complete();
    projects.pendingWrite = null;
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggleFinder).value, isFalse);

    // 写入失败时保留旧值并显示错误。
    projects.writeError = const GcmException(
      GcmErrorCode.permissionDenied,
      '拒绝写入',
    );
    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggleFinder).value, isFalse);
    expect(find.textContaining('拒绝写入'), findsOneWidget);
  });

  testWidgets('全局策略探针在已登记目录全部失败时回退 HOME；MCP 提供分拆 Claude/Codex 复制与路径展示', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        });

    final fallbackHome = Platform.environment['HOME'] ?? '/';
    final projects = _FakeProjects()
      ..directories = const ['/missing/one', '/missing/two']
      ..failingPaths = const {'/missing/one', '/missing/two'}
      ..revision = 2;
    final bridge = FakeContainerBridge();
    final mcp = _RunningMcpController(
      systemService: SystemService(bridge: bridge),
      containerService: ContainerService(bridge: bridge),
    );
    addTearDown(mcp.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(mcp: mcp, menuBar: _menuBar(), projects: projects),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(projects.probedPaths, [
      '/missing/one',
      '/missing/two',
      fallbackHome,
    ]);
    final toggle = tester.widget<SwitchListTile>(
      find.byKey(const Key('settings-global-auto-reclaim')),
    );
    expect(toggle.value, isTrue);
    expect(toggle.onChanged, isNotNull);

    await tester.tap(find.byKey(const Key('mcp-copy-config')));
    await tester.pump();
    final decoded = jsonDecode(copied!) as Map<String, Object?>;
    final servers = decoded['mcpServers']! as Map<String, Object?>;
    final server = servers['ghost-container-manager']! as Map<String, Object?>;
    expect(server['url'], 'http://127.0.0.1:35731/mcp');

    await tester.tap(find.byKey(const Key('mcp-copy-codex-config')));
    await tester.pump();
    expect(
      copied,
      '[mcp_servers.ghost-container-manager]\nurl = "http://127.0.0.1:35731/mcp"',
    );

    const proxyPath =
        '/Applications/Ghost Container Manager.app/Contents/MacOS/gcm-mcp-proxy';
    final endpointPath =
        '${(Platform.environment['HOME'] ?? '').isEmpty ? '~' : Platform.environment['HOME']}/Library/Application Support/$applicationBundleId/mcp-endpoint.json';
    expect(find.byKey(const Key('copy-value-$proxyPath')), findsOneWidget);
    expect(find.byKey(Key('copy-value-$endpointPath')), findsOneWidget);
  });
}

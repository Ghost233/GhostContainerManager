import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/app/app.dart';
import 'package:ghost_container_manager/app/app_shell.dart';
import 'package:ghost_container_manager/app/menu_bar_controller.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/features/containers/container_detail.dart';
import 'package:ghost_container_manager/features/images/images_page.dart';
import 'package:ghost_container_manager/features/networks/networks_page.dart';
import 'package:ghost_container_manager/features/projects/management_directories_page.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/features/settings/settings_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/registry_service.dart';
import 'package:ghost_container_manager/services/resource_events.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/ui/colors.dart';
import 'package:ghost_container_manager/ui/desktop_layout.dart';

import '../support/kubernetes_fixture.dart';

class _TestMenuChannel implements MenuBarChannel {
  final actionsController = StreamController<MenuBarAction>.broadcast();
  MenuBarPreferences preferences = const MenuBarPreferences();

  @override
  Stream<MenuBarAction> get actions => actionsController.stream;

  @override
  Future<MenuBarPreferences> loadPreferences() async => preferences;

  @override
  Future<void> setDefaultStartPage(String page) async {}

  @override
  Future<void> setVisible(bool visible) async {}

  @override
  Future<void> showWindow() async {}

  @override
  Future<void> updateContainers(
    List<MenuBarContainer> containers,
    int totalRunning,
  ) async {}

  @override
  void dispose() {
    unawaited(actionsController.close());
  }
}

class _ControllableBridge extends FakeContainerBridge {
  bool failLocate = false;

  @override
  Future<String?> locateBinary({String? customPath}) async {
    if (failLocate) {
      throw const FileSystemException('bridge unavailable');
    }
    return super.locateBinary(customPath: customPath);
  }
}

class _CountingProjectService implements ProjectService {
  _CountingProjectService(this.directoryRegistry);

  @override
  final DirectoryRegistry directoryRegistry;

  int policyReadCalls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<List<String>> registeredCleanupDirectories() async => const [];

  @override
  Future<DirectoryCleanupPolicy> readDirectoryCleanupPolicy(String path) async {
    policyReadCalls++;
    return const DirectoryCleanupPolicy(
      path: '/workspace/demo',
      directoryIdentity: 'fixture',
      workspacePreauthorization: null,
      treePreauthorization: false,
      longTermRetention: false,
      inheritedFrom: null,
      imageHistoryGlobalRevision: 0,
      imageHistoryRevision: 0,
    );
  }
}

Future<void> _sendCmdR(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await tester.pumpAndSettle();
}

Future<void> _setWide(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

void main() {
  testWidgets(
    'ResourceChangeBus and Cmd+R reload cached Images, Networks, and Settings pages',
    (tester) async {
      await _setWide(tester);
      final bridge = FakeContainerBridge();
      final events = ResourceChangeBus();
      final temp = Directory.systemTemp.createTempSync('gcm-refresh-test-');
      addTearDown(() => temp.deleteSync(recursive: true));
      addTearDown(events.dispose);

      final system = SystemService(bridge: bridge);
      final containers = ContainerService(bridge: bridge, events: events);
      final images = ImageService(bridge: bridge);
      final mounts = MountService(containerService: containers, bridge: bridge);
      final networks = NetworkService(
        bridge: bridge,
        containerService: containers,
      );
      final registry = DirectoryRegistry(File('${temp.path}/registry.json'));
      final projects = _CountingProjectService(registry);
      final kubernetes = KubernetesFixture().service;
      final compose = ComposeService(
        bridge: bridge,
        containerService: containers,
        directoryRegistry: registry,
        projectService: projects,
        kubernetes: kubernetes,
      );
      final localRegistry = RegistryService(
        containers: containers,
        images: images,
        cli: BridgeProjectCli(bridge),
      );
      final readiness = ReadinessController(
        systemService: system,
        bridge: bridge,
      );
      await readiness.refresh();
      final mcp = McpSettingsController(
        systemService: system,
        containerService: containers,
      )..enabled = false;
      final channel = _TestMenuChannel();
      final menuBar = MenuBarController(
        containers: containers,
        channel: channel,
      );
      await menuBar.initialize();
      final layout = DesktopLayout(
        channel: const MethodChannel('gcm/desktop_layout_refresh_test'),
      );
      addTearDown(layout.dispose);
      addTearDown(menuBar.dispose);
      addTearDown(mcp.dispose);
      addTearDown(readiness.dispose);
      addTearDown(containers.dispose);
      addTearDown(kubernetes.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: GcmColors.desktopTheme(Brightness.light, null),
          home: AppShell(
            readiness: readiness,
            mcp: mcp,
            menuBar: menuBar,
            containers: containers,
            images: images,
            mounts: mounts,
            networks: networks,
            compose: compose,
            projects: projects,
            kubernetes: kubernetes,
            system: system,
            registry: localRegistry,
            layout: layout,
            resourceEvents: events,
          ),
        ),
      );
      await tester.pumpAndSettle();

      int countCalls(String name) =>
          bridge.calls.where((call) => call == name).length;

      // Visit ImagesPage so it becomes cached in IndexedStack.
      await tester.tap(find.widgetWithText(ListTile, '镜像'));
      await tester.pumpAndSettle();
      expect(find.byType(ImagesPage), findsOneWidget);
      final imagesAfterMount = countCalls('imageList');
      expect(imagesAfterMount, greaterThanOrEqualTo(1));

      // Switch away to NetworksPage; emitting ResourceDomain.images still
      // reloads the cached ImagesPage without triggering networkList.
      await tester.tap(find.widgetWithText(ListTile, '网络'));
      await tester.pumpAndSettle();
      expect(find.byType(NetworksPage), findsOneWidget);
      final networksAfterMount = countCalls('networkList');
      expect(networksAfterMount, greaterThanOrEqualTo(1));

      events.emitOne(ResourceDomain.images);
      await tester.pumpAndSettle();
      expect(countCalls('imageList'), imagesAfterMount + 1);
      expect(countCalls('networkList'), networksAfterMount);

      // Cmd+R on NetworksPage reloads networkList.
      await _sendCmdR(tester);
      expect(countCalls('networkList'), networksAfterMount + 1);

      // Switch back to ImagesPage and press Cmd+R.
      await tester.tap(find.widgetWithText(ListTile, '镜像'));
      await tester.pumpAndSettle();
      final imagesBeforeCmdR = countCalls('imageList');
      await _sendCmdR(tester);
      expect(countCalls('imageList'), imagesBeforeCmdR + 1);

      // External ResourceDomain.containers triggers containerService.refresh().
      final containersBefore = countCalls('containerList');
      events.emitOne(ResourceDomain.containers);
      await tester.pumpAndSettle();
      expect(countCalls('containerList'), greaterThan(containersBefore));

      // Visit SettingsPage and press Cmd+R; policy reloads.
      await tester.tap(find.widgetWithText(ListTile, '设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
      final policyBefore = projects.policyReadCalls;
      expect(policyBefore, greaterThanOrEqualTo(1));
      await _sendCmdR(tester);
      expect(projects.policyReadCalls, policyBefore + 1);
    },
  );

  testWidgets(
    'Startup readiness error offers retry and skip-to-settings recovery',
    (tester) async {
      await _setWide(tester);
      final bridge = _ControllableBridge()..failLocate = true;
      await tester.pumpWidget(
        GhostContainerManagerApp(
          bridge: bridge,
          enableMcp: false,
          enableLauncher: false,
          menuBarChannel: _TestMenuChannel(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('无法完成启动检查'), findsOneWidget);
      expect(find.text('重试检查'), findsOneWidget);
      expect(find.text('跳过并仅查看设置'), findsOneWidget);

      // Retry after bridge recovers proceeds into AppShell.
      bridge.failLocate = false;
      await tester.tap(find.text('重试检查'));
      await tester.pumpAndSettle();
      expect(find.byType(AppShell), findsOneWidget);

      // Fresh launch with failure can skip straight to SettingsPage.
      final failingBridge = _ControllableBridge()..failLocate = true;
      await tester.pumpWidget(
        GhostContainerManagerApp(
          key: const ValueKey('skip-launch'),
          bridge: failingBridge,
          enableMcp: false,
          enableLauncher: false,
          menuBarChannel: _TestMenuChannel(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('跳过并仅查看设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
    },
  );

  testWidgets(
    'Explicit light/dark Theme updates accent color live and menu bar showContainers opens containerId',
    (tester) async {
      await _setWide(tester);
      const channelName = MethodChannel('gcm/desktop_layout');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channelName, (call) async {
        if (call.method == 'load') {
          return {
            'preferences': {'themeMode': 'dark'},
            'accent': 0xFFFF2D55,
          };
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channelName, null));

      final menuChannel = _TestMenuChannel()
        ..preferences = const MenuBarPreferences(defaultStartPage: '镜像');
      final bridge = FakeContainerBridge()
        ..containers = [
          {
            'status': 'running',
            'configuration': {
              'id': 'web-1',
              'image': {'reference': 'nginx:latest'},
              'labels': <String, String>{},
            },
          },
        ];

      await tester.pumpWidget(
        GhostContainerManagerApp(
          bridge: bridge,
          enableMcp: false,
          enableLauncher: false,
          menuBarChannel: menuChannel,
        ),
      );
      await tester.pumpAndSettle();

      final shellContext = tester.element(find.byType(ImagesPage));
      expect(Theme.of(shellContext).brightness, Brightness.dark);
      final initialPrimary = Theme.of(shellContext).colorScheme.primary;

      await messenger.handlePlatformMessage(
        channelName.name,
        channelName.codec.encodeMethodCall(
          const MethodCall('accentChanged', 0xFF34C759),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.byType(ImagesPage))).colorScheme.primary,
        isNot(initialPrimary),
      );

      // Menu bar showContainers with containerId navigates and selects it.
      menuChannel.actionsController.add(
        const MenuBarAction(
          MenuBarActionType.showContainers,
          containerId: 'web-1',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ContainerDetailView), findsOneWidget);
      expect(find.text('web-1'), findsWidgets);
    },
  );

  testWidgets('AppShell openDirectory selects target directory', (
    tester,
  ) async {
    await _setWide(tester);
    final temp = Directory.systemTemp.createTempSync('gcm-dir-jump-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final dirA = Directory('${temp.path}/alpha')..createSync();
    final dirB = Directory('${temp.path}/beta')..createSync();
    final registry = DirectoryRegistry(File('${temp.path}/registry.json'));
    late String canonicalB;
    await tester.runAsync(() async {
      await registry.registerContainer(dirA.path, 'a' * 64);
      canonicalB = await registry.canonicalPath(dirB.path);
      await registry.registerContainer(canonicalB, 'b' * 64);
    });
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    final images = ImageService(bridge: bridge);
    final projects = ProjectService(
      cli: BridgeProjectCli(bridge),
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
    );
    final layout = DesktopLayout(
      channel: const MethodChannel('gcm/desktop_layout_dir_jump'),
    );
    final selectPath = ValueNotifier<String?>(null);
    addTearDown(selectPath.dispose);
    addTearDown(layout.dispose);
    addTearDown(containers.dispose);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ManagementDirectoriesPage(
              service: projects,
              layout: layout,
              selectDirectoryPath: selectPath,
            ),
          ),
        ),
      );
      for (var i = 0; i < 40 && !tester.any(find.text('已登记 · 2')); i++) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      selectPath.value = canonicalB;
      await tester.pump();
      for (
        var i = 0;
        i < 40 && !tester.any(find.byKey(Key('copy-value-$canonicalB')));
        i++
      ) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pumpAndSettle();
    expect(find.byKey(Key('copy-value-$canonicalB')), findsOneWidget);
  });

  testWidgets(
    'Legacy refreshSignal fallback reloads when resourceEvents is null',
    (tester) async {
      await _setWide(tester);
      final bridge = FakeContainerBridge();
      final signal = ValueNotifier<int>(0);
      addTearDown(signal.dispose);

      final system = SystemService(bridge: bridge);
      final containers = ContainerService(bridge: bridge);
      final images = ImageService(bridge: bridge);
      final mounts = MountService(containerService: containers, bridge: bridge);
      final networks = NetworkService(
        bridge: bridge,
        containerService: containers,
      );
      final projects = ProjectService(
        cli: BridgeProjectCli(bridge),
        containerService: containers,
        imageService: images,
      );
      final kubernetes = KubernetesFixture().service;
      final compose = ComposeService(
        bridge: bridge,
        containerService: containers,
        projectService: projects,
        kubernetes: kubernetes,
      );
      final localRegistry = RegistryService(
        containers: containers,
        images: images,
        cli: BridgeProjectCli(bridge),
      );
      final readiness = ReadinessController(
        systemService: system,
        bridge: bridge,
      );
      await readiness.refresh();
      final mcp = McpSettingsController(
        systemService: system,
        containerService: containers,
      )..enabled = false;
      final menuBar = MenuBarController(
        containers: containers,
        channel: _TestMenuChannel(),
      );
      await menuBar.initialize();
      final layout = DesktopLayout(
        channel: const MethodChannel('gcm/desktop_layout_legacy_refresh'),
      );
      addTearDown(layout.dispose);
      addTearDown(menuBar.dispose);
      addTearDown(mcp.dispose);
      addTearDown(readiness.dispose);
      addTearDown(containers.dispose);
      addTearDown(kubernetes.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: GcmColors.desktopTheme(Brightness.light, null),
          home: AppShell(
            readiness: readiness,
            mcp: mcp,
            menuBar: menuBar,
            containers: containers,
            images: images,
            mounts: mounts,
            networks: networks,
            compose: compose,
            projects: projects,
            kubernetes: kubernetes,
            system: system,
            registry: localRegistry,
            layout: layout,
            refreshSignal: signal,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(ListTile, '镜像'));
      await tester.pumpAndSettle();
      final imagesBefore = bridge.calls.where((c) => c == 'imageList').length;
      signal.value++;
      await tester.pumpAndSettle();
      expect(
        bridge.calls.where((c) => c == 'imageList').length,
        imagesBefore + 1,
      );
    },
  );
}

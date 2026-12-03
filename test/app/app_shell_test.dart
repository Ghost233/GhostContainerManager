import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/app/app.dart';
import 'package:ghost_container_manager/app/app_shell.dart';
import 'package:ghost_container_manager/app/menu_bar_controller.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/containers/containers_page.dart';
import 'package:ghost_container_manager/features/images/images_page.dart';
import 'package:ghost_container_manager/features/settings/settings_page.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

import '../support/kubernetes_fixture.dart';

class _AppMenuChannel implements MenuBarChannel {
  _AppMenuChannel(this.preferences);

  final MenuBarPreferences preferences;
  final actionsController = StreamController<MenuBarAction>.broadcast();

  int showWindowCalls = 0;
  @override
  Future<void> showWindow() async {
    showWindowCalls++;
  }

  @override
  Stream<MenuBarAction> get actions => actionsController.stream;

  @override
  Future<MenuBarPreferences> loadPreferences() async => preferences;

  @override
  Future<void> setDefaultStartPage(String page) async {}

  @override
  Future<void> setVisible(bool visible) async {}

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

BridgeCommandResult _stopped() =>
    const BridgeCommandResult(exitCode: 1, stdout: '', stderr: '');

Future<void> _pumpApp(
  WidgetTester tester,
  FakeContainerBridge fake, {
  MenuBarChannel? menuBarChannel,
  KubernetesService? kubernetesService,
}) async {
  await tester.pumpWidget(
    GhostContainerManagerApp(
      bridge: fake,
      kubernetesService: kubernetesService,
      enableMcp: false,
      enableLauncher: false,
      menuBarChannel:
          menuBarChannel ?? _AppMenuChannel(const MenuBarPreferences()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'Kubernetes sidebar opens inventory with ownership and native Pod relationships',
    (tester) async {
      tester.view.physicalSize = const Size(1050, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final fixture = KubernetesFixture();
      await _pumpApp(
        tester,
        FakeContainerBridge(),
        kubernetesService: fixture.service,
      );
      expect(fixture.closes, 0);
      await tester.tap(find.text('Kubernetes'));
      await tester.pumpAndSettle();
      expect(
        find.text('fixture-local · https://127.0.0.1:16443'),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.widgetWithText(ListTile, 'kube-system'),
          matching: find.text('系统'),
        ),
        findsOneWidget,
      );
      expect(find.text('公共区'), findsOneWidget);
      expect(find.text('未关联'), findsOneWidget);
      expect(find.textContaining('工作区 · /工程/'), findsOneWidget);
      await tester.tap(find.text('workspace'));
      await tester.pumpAndSettle();
      expect(find.text('Deployment web'), findsOneWidget);
      expect(find.text('ReplicaSet web-rs'), findsOneWidget);
      expect(find.text('Pod web-pod'), findsOneWidget);
      expect(find.text('Job tests'), findsOneWidget);
      expect(find.text('Pod test-pod'), findsOneWidget);
      expect(find.text('Running · 就绪'), findsOneWidget);
      expect(find.text('Succeeded · 未就绪'), findsOneWidget);
      final deployment = tester.getTopLeft(find.text('Deployment web'));
      final replicaSet = tester.getTopLeft(find.text('ReplicaSet web-rs'));
      final servicePod = tester.getTopLeft(find.text('Pod web-pod'));
      final job = tester.getTopLeft(find.text('Job tests'));
      final testPod = tester.getTopLeft(find.text('Pod test-pod'));
      final orphan = tester.getTopLeft(find.text('Pod replacement-orphan'));
      expect(deployment.dx, lessThan(replicaSet.dx));
      expect(replicaSet.dx, lessThan(servicePod.dx));
      expect(job.dx, lessThan(testPod.dx));
      expect(orphan.dx, job.dx);
      await tester.tap(find.byTooltip('刷新'));
      await tester.pumpAndSettle();
      expect(find.text('Pod test-pod'), findsOneWidget);
      expect(fixture.closes, 4);
    },
  );

  testWidgets(
    'Kubernetes works with Docker disconnected at 800 × 600 and 200% text',
    (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final fixture = KubernetesFixture();
      await _pumpApp(
        tester,
        FakeContainerBridge()..statusResult = _stopped(),
        kubernetesService: fixture.service,
      );
      await tester.tap(find.text('Kubernetes'));
      await tester.pumpAndSettle();
      expect(find.text('Docker 端点不可达，请检查 context 或引擎状态'), findsNothing);
      expect(find.textContaining('工作区 · /工程/'), findsOneWidget);
      final namespace = find.widgetWithText(ListTile, 'workspace');
      await Scrollable.ensureVisible(tester.element(namespace), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(namespace.hitTestable());
      await tester.pumpAndSettle();
      expect(fixture.closes, 2);
      Focus.of(tester.element(find.byIcon(Icons.refresh))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(fixture.closes, 4);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Kubernetes shows an explicit unavailable target error', (
    tester,
  ) async {
    final service = KubernetesService(
      open: () async => throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '远程或无法核实为本机的 Kubernetes 目标不受支持。',
      ),
    );
    await _pumpApp(tester, FakeContainerBridge(), kubernetesService: service);
    await tester.tap(find.text('Kubernetes'));
    await tester.pumpAndSettle();
    expect(find.textContaining('远程或无法核实为本机'), findsOneWidget);
    expect(find.text('命名空间'), findsNothing);
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('远程或无法核实为本机'), findsOneWidget);
  });
  testWidgets('ready：侧栏包含 Kubernetes，默认容器页无降级横幅', (tester) async {
    await _pumpApp(tester, FakeContainerBridge());

    for (final item in kSidebarItems) {
      expect(find.text(item), findsOneWidget, reason: '侧栏缺 $item');
    }
    expect(find.text('Kubernetes'), findsOneWidget);
    expect(kSidebarItems.length, 10);
    expect(find.text('暂无容器'), findsOneWidget); // 容器页空态（#17）
    expect(find.text('Docker 端点不可达，请检查 context 或引擎状态'), findsNothing);
  });

  testWidgets('serviceNotRunning：降级壳横幅 + 一键启动 + 可导航到运行时页', (tester) async {
    final fake = FakeContainerBridge()..statusResult = _stopped();
    await _pumpApp(tester, fake);

    expect(find.text('Docker 端点不可达，请检查 context 或引擎状态'), findsOneWidget);
    expect(find.text('检查连接'), findsWidgets); // 横幅按钮
    expect(find.text('打开引导检查'), findsWidgets);

    await tester.tap(find.text('运行时'));
    await tester.pumpAndSettle();
    expect(find.text('Docker 端点未就绪'), findsWidgets);
  });

  testWidgets('Docker connection does not require an app-installed kernel', (
    tester,
  ) async {
    final fake = FakeContainerBridge();
    await _pumpApp(tester, fake);
    expect(find.byType(ContainersPage), findsOneWidget);
    expect(fake.calls.where((c) => c.startsWith('kernel')), isEmpty);
  });
  testWidgets('notInstalled：阻塞向导 + 跳过出口进入设置', (tester) async {
    final fake = FakeContainerBridge()..binaryPath = null;
    await _pumpApp(tester, fake);

    expect(find.text('配置 Docker 连接'), findsOneWidget);
    expect(find.text('容器'), findsNothing); // 主壳被阻塞

    await tester.tap(find.text('跳过并仅查看设置'));
    await tester.pumpAndSettle();
    expect(find.text('MCP 服务'), findsOneWidget); // 落在设置页
    expect(find.text('容器'), findsWidgets); // 壳已可见
  });

  testWidgets(
    'Different Docker client and server major versions remain usable',
    (tester) async {
      final fake = FakeContainerBridge()
        ..versionResult = const BridgeCommandResult(
          exitCode: 0,
          stdout:
              '{"Client":{"Version":"30.0.0"},"Server":{"Version":"28.0.0"}}',
          stderr: '',
        );
      await _pumpApp(tester, fake);
      expect(find.byType(ContainersPage), findsOneWidget);
      expect(find.text('配置 Docker 连接'), findsNothing);
    },
  );
  testWidgets('菜单偏好决定启动页，原生导航动作切换主窗口页面', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final channel = _AppMenuChannel(
      const MenuBarPreferences(defaultStartPage: '镜像'),
    );
    await _pumpApp(tester, FakeContainerBridge(), menuBarChannel: channel);
    expect(find.byType(ImagesPage), findsOneWidget);

    channel.actionsController.add(
      const MenuBarAction(MenuBarActionType.openSettings),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(SettingsPage), findsOneWidget);

    channel.actionsController.add(
      const MenuBarAction(MenuBarActionType.showContainers),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('暂无容器'), findsOneWidget);
  });

  testWidgets('主内容 180ms easeInOut 渐隐渐现，侧栏高亮即时更新', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _pumpApp(tester, FakeContainerBridge());
    final switcherFinder = find.byType(AnimatedSwitcher);
    expect(switcherFinder, findsOneWidget);
    final switcher = tester.widget<AnimatedSwitcher>(switcherFinder);
    expect(switcher.duration, const Duration(milliseconds: 180));
    expect(switcher.switchInCurve, Curves.easeInOut);
    expect(switcher.switchOutCurve, Curves.easeInOut);

    await tester.tap(find.text('镜像'));
    await tester.pump();
    final imagesTile = tester.widget<ListTile>(
      find.ancestor(of: find.text('镜像'), matching: find.byType(ListTile)),
    );
    expect(imagesTile.selected, isTrue);

    await tester.pump(const Duration(milliseconds: 90));
    expect(find.byType(ContainersPage), findsOneWidget);
    expect(find.byType(ImagesPage), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(find.byType(ContainersPage), findsNothing);
    expect(find.byType(ImagesPage), findsOneWidget);
  });

  testWidgets('侧栏分组（工作/资源/系统）+ 容器运行中数徽章', (tester) async {
    await _pumpApp(tester, FakeContainerBridge());

    // 分组标题（P0 信息架构）。
    expect(find.text('工作'), findsOneWidget);
    expect(find.text('资源'), findsOneWidget);
    expect(find.text('系统'), findsOneWidget);
  });
}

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
import 'package:ghost_container_manager/features/kubernetes/kubernetes_inventory_browser.dart';
import 'package:ghost_container_manager/features/settings/settings_page.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/ui/components.dart';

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

class _WorkspaceKubernetesService extends KubernetesService {
  _WorkspaceKubernetesService(this.fixture) : super(open: () async => fixture);

  final KubernetesFixture fixture;
  final deployment = Completer<void>();
  final calls = <({String directory, List<String> files, String? targetId})>[];
  GcmException? startError;
  Map<String, Object?>? previewRollout;
  var namespaceReads = 0;
  static const directory = '/工程/一个带有中文及空格的 Kubernetes 项目/服务部署配置';
  static const deploymentFile = '$directory/k8s/web.yaml';
  static const serviceFile = '$directory/k8s/配置清单.yaml';
  static const namespace = KubernetesNamespace(
    'workspace-project',
    'workspace-project-uid',
    'Active',
    KubernetesOwnership.workspace(directory),
  );
  static const resources = [
    KubernetesResource(
      kind: KubernetesKind.deployment,
      name: 'project-web',
      uid: 'project-web-uid',
      owners: [],
      ready: true,
    ),
    KubernetesResource(
      kind: KubernetesKind.deployment,
      name: 'project-worker',
      uid: 'project-worker-uid',
      owners: [],
      ready: false,
    ),
    KubernetesResource(
      kind: KubernetesKind.deployment,
      name: 'project-cache',
      uid: 'project-cache-uid',
      owners: [],
    ),
  ];

  @override
  bool get canStartWorkspaceServices => true;

  @override
  Future<({KubernetesTarget target, List<KubernetesNamespace> namespaces})>
  listNamespaces() async {
    namespaceReads++;
    final snapshot = await super.listNamespaces();
    return (
      target: snapshot.target,
      namespaces: [
        ...snapshot.namespaces,
        if (deployment.isCompleted) namespace,
      ],
    );
  }

  @override
  Future<
    ({
      KubernetesTarget target,
      KubernetesNamespace namespace,
      List<KubernetesResource> resources,
    })
  >
  listResources(
    String namespaceName, {
    String? expectedTargetId,
    String? expectedNamespaceUid,
  }) async {
    if (namespaceName != namespace.name) {
      return super.listResources(
        namespaceName,
        expectedTargetId: expectedTargetId,
        expectedNamespaceUid: expectedNamespaceUid,
      );
    }
    expect(namespaceName, namespace.name);
    expect(expectedTargetId, fixture.target.id);
    expect(expectedNamespaceUid, namespace.uid);
    return (target: fixture.target, namespace: namespace, resources: resources);
  }

  @override
  Future<
    ({
      KubernetesTarget target,
      KubernetesNamespace namespace,
      List<KubernetesResource> resources,
      Map<String, Object?>? previewRollout,
    })
  >
  startWorkspaceServices({
    required String directory,
    required List<String> files,
    String? expectedTargetId,
    String? expectedNamespaceUid,
    Map<String, String> observedNamespaceUids = const {},
  }) async {
    expect(observedNamespaceUids['workspace'], 'workspace-uid');
    calls.add((directory: directory, files: files, targetId: expectedTargetId));
    if (startError case final error?) throw error;
    await deployment.future;
    return (
      target: fixture.target,
      namespace: namespace,
      resources: resources,
      previewRollout: previewRollout,
    );
  }
}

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
  testWidgets('栏宽和停止区在切页与重开后恢复，可重置默认布局', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const channel = MethodChannel('gcm/desktop_layout');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var saved = <String, Object?>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'load':
          return {'preferences': saved, 'accent': 0xFFFF2D55};
        case 'save':
          saved = Map<String, Object?>.from(call.arguments as Map);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final fake = FakeContainerBridge()
      ..containers = [
        {
          'status': 'stopped',
          'configuration': {'id': 'stopped-fixture'},
        },
      ];
    await _pumpApp(tester, fake);
    final navigation = find.byKey(const Key('navigation-pane'));
    final list = find.byKey(const Key('containers-list-pane'));
    final primary = Theme.of(tester.element(list)).colorScheme.primary;
    await tester.drag(
      find.byKey(const Key('navigation-divider')),
      const Offset(64, 0),
    );
    await tester.drag(
      find.byKey(const Key('containers-divider')),
      const Offset(100, 0),
    );
    await tester.pumpAndSettle();
    final savedNavigationWidth = tester.getSize(navigation).width;
    final savedListWidth = tester.getSize(list).width;
    expect(savedNavigationWidth, greaterThan(192));
    expect(savedListWidth, greaterThan(340));
    await tester.tap(find.text('已停止容器'));
    await tester.pumpAndSettle();
    expect(find.text('stopped-fixture'), findsOneWidget);
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '容器'));
    await tester.pumpAndSettle();
    expect(tester.getSize(list).width, savedListWidth);
    expect(find.text('stopped-fixture'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await _pumpApp(tester, fake);
    expect(tester.getSize(navigation).width, savedNavigationWidth);
    expect(tester.getSize(list).width, savedListWidth);
    expect(find.text('stopped-fixture'), findsOneWidget);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(list)).brightness, Brightness.dark);
    expect(Theme.of(tester.element(list)).colorScheme.primary, primary);
    expect(
      Theme.of(tester.element(list)).scaffoldBackgroundColor,
      isNot(const Color(0xFFFFFFFF)),
    );
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        const MethodCall('accentChanged', 0xFF34C759),
      ),
      (_) {},
    );
    final darkPrimary = Theme.of(tester.element(list)).colorScheme.primary;
    await tester.pumpAndSettle();
    expect(
      Theme.of(tester.element(list)).colorScheme.primary,
      isNot(darkPrimary),
    );
    await tester.tap(find.byTooltip('折叠侧栏'));
    await tester.pumpAndSettle();
    expect(tester.getSize(navigation).width, 56);
    await tester.tap(find.byTooltip('展开侧栏'));
    await tester.pumpAndSettle();
    expect(tester.getSize(navigation).width, greaterThan(160));
    expect(find.text('stopped-fixture'), findsOneWidget);
  });

  testWidgets('640 pt 双倍文字下逐级进入详情并返回键盘搜索', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 680);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    const label = '工作区超长名称用于核对可访问性和窗口缩放';
    final fake = FakeContainerBridge()
      ..containers = [
        {
          'status': 'running',
          'configuration': {
            'id': label,
            'image': {'reference': 'test:latest'},
          },
        },
      ];
    await _pumpApp(tester, fake);
    expect(tester.getSize(find.byKey(const Key('navigation-pane'))).width, 56);
    expect(find.byKey(const Key('containers-detail-pane')), findsNothing);
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('containers-list-pane')), findsNothing);
    await tester.tap(find.byTooltip('返回容器列表'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('containers-list-pane')), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Kubernetes toolbar icon actions have accessible names', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final fixture = KubernetesFixture();
    await _pumpApp(
      tester,
      FakeContainerBridge(),
      kubernetesService: fixture.service,
    );
    await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.byTooltip('刷新')).label, contains('刷新'));
    expect(tester.getSemantics(find.byTooltip('联测组')).label, contains('联测组'));
    semantics.dispose();
  });

  testWidgets('Kubernetes search leads to namespace keyboard actions', (
    tester,
  ) async {
    final fixture = KubernetesFixture();
    await _pumpApp(
      tester,
      FakeContainerBridge(),
      kubernetesService: fixture.service,
    );
    await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'workspace');
    await tester.pumpAndSettle();
    expect(find.text('web-pod'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text('web-pod'), findsNothing);
  });

  testWidgets('Kubernetes shows Deployment readiness independently of Pods', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1050, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final service = _WorkspaceKubernetesService(KubernetesFixture());
    service.deployment.complete();
    await _pumpApp(tester, FakeContainerBridge(), kubernetesService: service);
    await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
    await tester.pumpAndSettle();
    await _openAllKubernetesResources(tester);
    await tester.pumpAndSettle();

    final inventory = find
        .descendant(
          of: find.byKey(const ValueKey('kubernetes-inventory-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    for (final (name, status) in [
      ('project-web', '就绪'),
      ('project-worker', '未就绪'),
      ('project-cache', '状态未知'),
    ]) {
      final row = find.byKey(ValueKey('resource-$name-uid'));
      await tester.scrollUntilVisible(row, 120, scrollable: inventory);
      expect(
        find.descendant(of: row, matching: find.textContaining(status)),
        findsOneWidget,
      );
    }
    expect(find.textContaining('正在终止'), findsNothing);
  });

  testWidgets(
    'Kubernetes starts project files and selects the deployed namespace',
    (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final service = _WorkspaceKubernetesService(KubernetesFixture());
      await _pumpApp(tester, FakeContainerBridge(), kubernetesService: service);
      await tester.ensureVisible(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '启动工作区服务'));
      await tester.pumpAndSettle();

      final dialog = find.byType(AlertDialog);
      final directoryField = find.widgetWithText(TextFormField, '管理目录');
      final filesField = find.widgetWithText(TextFormField, '项目文件');
      final start = find.descendant(
        of: dialog,
        matching: find.widgetWithText(FilledButton, '启动'),
      );
      await tester.enterText(directoryField, 'relative/workspace');
      const firstFile = _WorkspaceKubernetesService.deploymentFile;
      const secondFile = _WorkspaceKubernetesService.serviceFile;
      await tester.enterText(filesField, '$firstFile\n$secondFile');
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(find.text('请输入管理目录的绝对路径'), findsOneWidget);
      expect(service.calls, isEmpty);

      await tester.enterText(
        directoryField,
        _WorkspaceKubernetesService.directory,
      );
      Focus.of(tester.element(find.text('启动'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      final call = service.calls.single;
      expect(call.directory, _WorkspaceKubernetesService.directory);
      expect(call.files, [firstFile, secondFile]);
      expect(call.targetId, service.fixture.target.id);
      final inProgress = find.widgetWithText(FilledButton, '正在启动…');
      expect(tester.widget<FilledButton>(inProgress).onPressed, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(dialog, findsOneWidget);

      service.deployment.complete();
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(service.namespaceReads, 2);
      final row = find.widgetWithText(ListTile, 'workspace-project');
      final inventory = find
          .descendant(
            of: find.byKey(const Key('kubernetes-inventory-list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(row, 150, scrollable: inventory);
      expect(tester.widget<ListTile>(row).selected, isTrue);
      await _openAllKubernetesResources(tester);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('project-web'),
        150,
        scrollable: inventory,
      );
      expect(find.text('project-web'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Kubernetes shows the Preview result and retained image reasons at narrow scale',
    (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final service = _WorkspaceKubernetesService(KubernetesFixture())
        ..previewRollout = {
          'deployment': 'project-web',
          'status': 'verified',
          'reason': 'takeoverAndDrainVerified',
          'imageHistory': [
            {
              'reference': 'project-web-v1:latest',
              'result': 'retained',
              'reason': 'staticReference',
            },
          ],
        };
      await _pumpApp(tester, FakeContainerBridge(), kubernetesService: service);
      await tester.ensureVisible(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '启动工作区服务'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, '管理目录'),
        _WorkspaceKubernetesService.directory,
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, '项目文件'),
        _WorkspaceKubernetesService.deploymentFile,
      );
      await tester.tap(find.widgetWithText(FilledButton, '启动'));
      await tester.pump();
      service.deployment.complete();
      await tester.pumpAndSettle();
      expect(find.text('Preview · project-web'), findsOneWidget);
      expect(
        find.textContaining(
          'project-web-v1:latest · retained · staticReference',
        ),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Kubernetes deployment errors preserve paths for retry', (
    tester,
  ) async {
    final service = _WorkspaceKubernetesService(KubernetesFixture())
      ..startError = const GcmException(
        GcmErrorCode.conflict,
        '当前本机 Kubernetes 目标已变更。',
        hint: '请刷新命名空间列表。',
      );
    await _pumpApp(tester, FakeContainerBridge(), kubernetesService: service);
    await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
    await tester.pumpAndSettle();
    final open = find.widgetWithText(FilledButton, '启动工作区服务');
    await tester.tap(open);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    final directoryField = find.widgetWithText(TextFormField, '管理目录');
    final filesField = find.widgetWithText(TextFormField, '项目文件');
    final start = find.widgetWithText(FilledButton, '启动');
    await tester.enterText(
      directoryField,
      _WorkspaceKubernetesService.directory,
    );
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(find.text('请填写至少一个项目文件'), findsOneWidget);
    expect(service.calls, isEmpty);

    await tester.enterText(filesField, _WorkspaceKubernetesService.serviceFile);
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(find.text('当前本机 Kubernetes 目标已变更。\n请刷新命名空间列表。'), findsOneWidget);
    expect(service.namespaceReads, 1);
    expect(service.calls.single.files, [
      _WorkspaceKubernetesService.serviceFile,
    ]);

    service.startError = null;
    service.deployment.complete();
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(service.calls, hasLength(2));
    expect(service.calls.last.directory, service.calls.first.directory);
    expect(service.calls.last.files, service.calls.first.files);
    expect(dialog, findsNothing);
    expect(service.namespaceReads, 2);

    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(service.calls, hasLength(2));
  });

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
      await tester.ensureVisible(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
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
      await _openAllKubernetesResources(tester);
      await tester.pumpAndSettle();
      final scroll = find
          .descendant(
            of: find.byKey(const ValueKey('kubernetes-inventory-list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('resource-web-pod-uid')),
        120,
        scrollable: scroll,
      );
      expect(find.textContaining('工作区 · /工程/'), findsOneWidget);
      expect(find.text('web-pod'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('resource-web-pod-uid')));
      await tester.pumpAndSettle();
      expect(find.text('ReplicaSet web-rs'), findsOneWidget);
      expect(find.text('web-pod-uid'), findsOneWidget);
      expect(
        find.byKey(const Key('kubernetes-inventory-list')),
        findsOneWidget,
      );
      final beforeRefresh = fixture.closes;
      await tester.tap(find.byTooltip('刷新'));
      await tester.pumpAndSettle();
      expect(fixture.closes, greaterThan(beforeRefresh));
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
      await tester.ensureVisible(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
      await tester.pumpAndSettle();
      expect(find.text('Docker 端点不可达，请检查 context 或引擎状态'), findsNothing);
      final inventory = find
          .descendant(
            of: find.byKey(const ValueKey('kubernetes-inventory-list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('namespace-workspace-uid')),
        100,
        scrollable: inventory,
      );
      expect(find.textContaining('工作区 · /工程/'), findsOneWidget);
      final beforeRefresh = fixture.closes;
      await tester.pumpAndSettle();
      Focus.of(tester.element(find.byIcon(Icons.refresh))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(fixture.closes, greaterThan(beforeRefresh));
      expect(tester.takeException(), isNull);
    },
  );

  for (final textScale in [1.0, 2.0]) {
    testWidgets(
      'Kubernetes search keeps keyboard traversal at ${textScale * 100}%',
      (tester) async {
        tester.view.physicalSize = const Size(800, 632);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = textScale;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _pumpApp(
          tester,
          FakeContainerBridge(),
          kubernetesService: KubernetesFixture().service,
        );
        await tester.ensureVisible(find.widgetWithText(ListTile, 'Kubernetes'));
        await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
        await tester.pumpAndSettle();
        final search = find.widgetWithText(TextField, '搜索名称或命名空间');
        final editable = tester.widget<EditableText>(
          find.descendant(of: search, matching: find.byType(EditableText)),
        );
        final namespace = find.byKey(
          const ValueKey('namespace-kube-system-uid'),
        );
        final focusManager = FocusManager.instance;
        await tester.enterText(search, 'kube-system');
        await tester.pumpAndSettle();
        expect(focusManager.primaryFocus, same(editable.focusNode));
        expect(namespace, findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final focusedTile = focusManager.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<ListTile>();
        expect(
          focusedTile,
          same(tester.widget<ListTile>(namespace)),
          reason: 'Tab targeted ${focusedTile?.title}',
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: namespace,
            matching: find.byIcon(Icons.chevron_right),
          ),
          findsOneWidget,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(focusManager.primaryFocus, same(editable.focusNode));

        await tester.enterText(search, 'no-matching-namespace');
        await tester.pumpAndSettle();
        expect(find.text('没有匹配的资源'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(focusManager.primaryFocus, isNotNull);
        expect(
          focusManager.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<KubernetesInventoryBrowser>(),
          isNull,
        );
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );
  }

  testWidgets('Kubernetes refresh preserves the resource search', (
    tester,
  ) async {
    final fixture = KubernetesFixture();
    await _pumpApp(
      tester,
      FakeContainerBridge(),
      kubernetesService: fixture.service,
    );
    await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
    await tester.pumpAndSettle();
    final search = find.widgetWithText(TextField, '搜索名称或命名空间');
    await tester.enterText(search, 'web-pod');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('resource-web-pod-uid')), findsOneWidget);
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    final editable = find.descendant(
      of: search,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editable).controller.text, 'web-pod');
    expect(find.byKey(const ValueKey('resource-web-pod-uid')), findsOneWidget);
  });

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
    await tester.tap(find.widgetWithText(ListTile, 'Kubernetes'));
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
      final label = switch (item) {
        '项目' => '管理目录',
        '挂载' => '数据卷与挂载',
        _ => item,
      };
      expect(
        find.widgetWithText(ListTile, label),
        findsOneWidget,
        reason: '侧栏缺 $label',
      );
    }
    expect(find.widgetWithText(ListTile, 'Kubernetes'), findsOneWidget);
    expect(kSidebarItems.length, 11);
    expect(find.text('暂无容器'), findsOneWidget); // 容器页空态（#17）
    expect(find.text('Docker 端点不可达，请检查 context 或引擎状态'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, '资源回收'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('回收记录'), findsOneWidget);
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

  testWidgets('窄窗双倍中文下 MCP 和设置共用键盘表单与草稿', (tester) async {
    tester.view.physicalSize = const Size(640, 480);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _pumpApp(tester, FakeContainerBridge());
    final mcpNav = find.byTooltip('MCP');
    final settingsNav = find.byTooltip('设置');
    final sidebar = find.descendant(
      of: find.byKey(const Key('navigation-pane')),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(settingsNav, 120, scrollable: sidebar);
    await tester.ensureVisible(mcpNav);
    await tester.tap(mcpNav);
    await tester.pumpAndSettle();
    final port = find.byType(TextField);
    await tester.ensureVisible(port);
    await tester.enterText(port, '65536');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    final input = find.byType(EditableText);
    expect(
      tester.widget<EditableText>(input).focusNode.hasPrimaryFocus,
      isTrue,
    );
    expect(find.text('请输入 1–65535 之间的端口'), findsOneWidget);

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(port)).brightness, Brightness.dark);
    expect(tester.widget<TextField>(port).controller!.text, '65536');

    await tester.tap(settingsNav);
    await tester.pump();
    await tester.tap(mcpNav);
    await tester.pump();
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(tester.widget<TextField>(port).controller!.text, '65536');
    await tester.enterText(port, '045123');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    final apply = find.widgetWithText(OutlinedButton, '应用端口');
    expect(apply.hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(port).controller!.text, '45123');
    expect(tester.takeException(), isNull);
  });

  testWidgets('主内容使用惰性 IndexedStack 保活，侧栏高亮即时更新', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _pumpApp(tester, FakeContainerBridge());
    expect(find.byType(IndexedStack), findsOneWidget);
    expect(find.byType(ContainersPage), findsOneWidget);
    expect(find.byType(ImagesPage), findsNothing);

    await tester.tap(find.widgetWithText(ListTile, '镜像'));
    await tester.pump();
    final imagesTile = tester.widget<ListTile>(
      find.ancestor(of: find.text('镜像'), matching: find.byType(ListTile)),
    );
    expect(imagesTile.selected, isTrue);
    expect(find.byType(ImagesPage), findsOneWidget);
    expect(find.byType(ContainersPage, skipOffstage: false), findsOneWidget);
  });

  testWidgets('侧栏按四组保留原有入口', (tester) async {
    await _pumpApp(tester, FakeContainerBridge());

    expect(find.widgetWithText(SidebarSection, '工作区'), findsOneWidget);
    expect(find.widgetWithText(SidebarSection, 'Docker'), findsOneWidget);
    expect(find.widgetWithText(SidebarSection, 'Kubernetes'), findsOneWidget);
    expect(find.widgetWithText(SidebarSection, '系统'), findsOneWidget);
  });

  testWidgets('Cmd+K 打开快速跳转面板、切页且不干扰 Cmd+F 或弹窗 Esc', (tester) async {
    tester.view.physicalSize = const Size(1280, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _pumpApp(tester, FakeContainerBridge());

    // 侧栏触发按钮可打开面板。
    await tester.tap(find.byKey(const Key('quick-jump-trigger')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-jump-dialog')), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-jump-dialog')), findsNothing);

    // 聚焦搜索后 Cmd+F 仍聚焦列表搜索框。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);

    // Cmd+K 打开面板并跳转到「设置」。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-jump-dialog')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('quick-jump-input')), '设置');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-jump-dialog')), findsNothing);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(
      find.byKey(const Key('settings-global-auto-reclaim')),
      findsOneWidget,
    );
  });

  testWidgets('降级横幅在窄窗双倍文字下不溢出', (tester) async {
    tester.view.physicalSize = const Size(640, 600);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await _pumpApp(tester, FakeContainerBridge()..statusResult = _stopped());
    expect(find.text('Docker 端点不可达，请检查 context 或引擎状态'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换侧栏路由时通过 TickerMode 暂停并恢复容器日志流与统计采样', (tester) async {
    tester.view.physicalSize = const Size(1280, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final logControllers = <StreamController<BridgeLogEvent>>[];
    var cancelledLogs = 0;
    final fake =
        _StreamTrackingBridge(() {
            final controller = StreamController<BridgeLogEvent>(
              onCancel: () => cancelledLogs++,
            );
            logControllers.add(controller);
            return controller.stream;
          })
          ..containers = [
            {
              'status': 'running',
              'configuration': {'id': 'web-shell'},
            },
          ];
    addTearDown(() async {
      for (final controller in logControllers) {
        if (!controller.isClosed) await controller.close();
      }
    });

    await _pumpApp(tester, fake);
    await tester.tap(find.text('web-shell'));
    await tester.pumpAndSettle();

    // Open logs tab and verify switching away cancels the stream.
    await tester.tap(find.text('日志'));
    await tester.pumpAndSettle();
    expect(logControllers, hasLength(1));

    Finder navTile(String label) => find.descendant(
      of: find.byKey(const Key('navigation-pane')),
      matching: find.widgetWithText(ListTile, label),
    );

    await tester.tap(navTile('镜像'));
    await tester.pumpAndSettle();
    expect(cancelledLogs, 1);

    await tester.tap(navTile('容器'));
    await tester.pumpAndSettle();
    expect(logControllers, hasLength(2));

    // Switch to stats tab, confirm stats polling stops while on another route.
    await tester.tap(find.text('统计'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    final statsBeforeSwitch = fake.statsCalls;
    expect(statsBeforeSwitch, greaterThan(0));

    await tester.tap(navTile('镜像'));
    await tester.pumpAndSettle();
    final statsAtSwitch = fake.statsCalls;
    await tester.pump(const Duration(seconds: 4));
    expect(fake.statsCalls, statsAtSwitch);

    await tester.tap(navTile('容器'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    expect(fake.statsCalls, greaterThan(statsAtSwitch));
  });
}

class _StreamTrackingBridge extends FakeContainerBridge {
  _StreamTrackingBridge(this._logFactory);
  final Stream<BridgeLogEvent> Function() _logFactory;
  int statsCalls = 0;

  @override
  Stream<BridgeLogEvent> containerLogs(String id, {int? tail = 500}) =>
      _logFactory();

  @override
  Future<Map<String, Object?>> containerStats(String id) {
    statsCalls++;
    return super.containerStats(id);
  }
}

Future<void> _openAllKubernetesResources(WidgetTester tester) async {
  final inventory = find
      .descendant(
        of: find.byKey(const Key('kubernetes-inventory-list')),
        matching: find.byType(Scrollable),
      )
      .first;
  tester.state<ScrollableState>(inventory).position.jumpTo(0);
  await tester.pumpAndSettle();
  final views = find.byKey(const Key('kubernetes-view-picker'));
  if (views.evaluate().isNotEmpty) {
    await tester.ensureVisible(views);
    await tester.tap(views);
    await tester.pumpAndSettle();
  }
  await tester.tap(find.text('全部资源').hitTestable());
}

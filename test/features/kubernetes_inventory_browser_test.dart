import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/kubernetes/kubernetes_inventory_browser.dart';
import 'package:ghost_container_manager/services/container_models.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/ui/colors.dart';
import 'package:ghost_container_manager/ui/desktop_layout.dart';

void main() {
  const alpha = KubernetesNamespace(
    'alpha',
    'alpha-uid',
    'Active',
    KubernetesOwnership.workspace('/工程/非常长的项目目录'),
  );
  const beta = KubernetesNamespace(
    'beta',
    'beta-uid',
    'Active',
    KubernetesOwnership.public(),
  );
  const pod = KubernetesResource(
    kind: KubernetesKind.pod,
    name: 'api-pod',
    uid: 'pod-uid',
    phase: 'Running',
    ready: true,
    owners: [
      KubernetesOwnerReference(
        apiVersion: 'apps/v1',
        kind: 'ReplicaSet',
        name: 'api-rs',
        uid: 'rs-uid',
        controller: true,
      ),
    ],
  );
  const service = KubernetesResource(
    kind: KubernetesKind.service,
    name: 'api-service',
    uid: 'service-uid',
    owners: [],
  );
  const failed = KubernetesResource(
    kind: KubernetesKind.pod,
    name: 'worker-pod',
    uid: 'worker-uid',
    phase: 'Failed',
    ready: false,
    owners: [],
    testRecordState: KubernetesTestRecordState.pendingIdentification,
  );

  Future<void> showBrowser(
    WidgetTester tester, {
    Size size = const Size(1200, 800),
    double scale = 1,
    List<KubernetesResource> extraPods = const [],
    List<ContainerSnapshotInfo> runtime = const [],
    Map<String, String> errors = const {},
    DesktopLayout? layout,
    ValueChanged<KubernetesNamespace?>? onSelectNamespace,
    void Function(String, String)? onOpenTestRecord,
    KubernetesResource alphaPod = pod,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: KubernetesInventoryBrowser(
            namespaces: const [alpha, beta],
            resources: {
              'alpha-uid': [alphaPod, service],
              'beta-uid': [failed, ...extraPods],
            },
            pending: const {},
            errors: errors,
            runtime: runtime,
            layout: layout,
            targetId: 'fixture',
            selectedNamespace: null,
            onSelectNamespace: onSelectNamespace ?? (_) {},
            onOpenTestRecord: onOpenTestRecord,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('search keeps verified parent rows and restores disclosure', (
    tester,
  ) async {
    await showBrowser(
      tester,
      extraPods: const [
        KubernetesResource(
          kind: KubernetesKind.deployment,
          name: 'deploy',
          uid: 'deploy-uid',
          owners: [],
        ),
        KubernetesResource(
          kind: KubernetesKind.pod,
          name: 'broken',
          uid: 'broken-uid',
          owners: [
            KubernetesOwnerReference(
              apiVersion: 'apps/v1',
              kind: 'Deployment',
              name: 'deploy',
              uid: 'deploy-uid',
              controller: true,
            ),
          ],
          phase: 'Failed',
        ),
      ],
    );
    expect(find.text('deploy'), findsOneWidget);
    expect(find.text('broken'), findsOneWidget);
    await tester.tap(find.byTooltip('收起 deploy'));
    await tester.pumpAndSettle();
    expect(find.text('broken'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('resource-deploy-uid')),
        matching: find.text('1 个异常'),
      ),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextField), 'broken');
    await tester.pumpAndSettle();
    expect(find.text('deploy'), findsOneWidget);
    expect(find.byKey(const ValueKey('resource-broken-uid')), findsOneWidget);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(find.text('broken'), findsNothing);
  });

  testWidgets(
    'keeps runtime evidence unique and history out of current totals',
    (tester) async {
      const recovered = KubernetesResource(
        kind: KubernetesKind.pod,
        name: 'recovered',
        uid: 'recovered-uid',
        phase: 'Running',
        ready: true,
        owners: [],
        containers: [
          KubernetesContainer(
            name: 'setup',
            state: 'Terminated',
            initializing: true,
            exitCode: 0,
          ),
          KubernetesContainer(
            name: 'orders',
            state: 'Running',
            id: 'docker://current-id',
          ),
          KubernetesContainer(
            name: 'orders',
            state: 'Terminated',
            id: 'docker://past-id',
            historical: true,
            abnormal: true,
            exitCode: 137,
          ),
        ],
      );
      await showBrowser(
        tester,
        alphaPod: recovered,
        runtime: [
          _runtime('current-id', 'orders', 'recovered-uid'),
          _runtime('past-id', 'orders', 'recovered-uid'),
          _runtime('sandbox-id', 'POD', 'recovered-uid'),
          _runtime('old-sandbox-id', 'POD', 'replaced-uid'),
        ],
      );
      final recoveredRow = find.byKey(const ValueKey('resource-recovered-uid'));
      expect(
        find.descendant(of: recoveredRow, matching: find.textContaining('个异常')),
        findsNothing,
      );
      expect(find.text('orders'), findsNothing);
      await tester.tap(find.byTooltip('展开 recovered'));
      await tester.pumpAndSettle();
      expect(find.text('orders'), findsNWidgets(2));
      expect(find.text('POD'), findsOneWidget);
      expect(find.textContaining('历史实例'), findsOneWidget);
      expect(find.textContaining('初始化容器'), findsOneWidget);
      await tester.tap(find.text('POD'));
      await tester.pumpAndSettle();
      expect(find.text('sandbox-id'), findsOneWidget);
      expect(find.text('Docker 的 Kubernetes 沙箱标签'), findsOneWidget);
      await tester.tap(find.text('原始容器'));
      await tester.pumpAndSettle();
      expect(find.text('orders'), findsNWidgets(2));
      expect(find.text('POD'), findsNWidgets(2));
      expect(find.textContaining('归属未核实'), findsOneWidget);
      expect(find.byKey(const ValueKey('namespace-alpha-uid')), findsNothing);
    },
  );

  testWidgets('refresh with a replacement UID clears same-name details', (
    tester,
  ) async {
    await showBrowser(tester);
    await tester.tap(find.byKey(const ValueKey('resource-pod-uid')));
    await tester.pumpAndSettle();
    expect(find.text('pod-uid'), findsOneWidget);
    await showBrowser(
      tester,
      alphaPod: const KubernetesResource(
        kind: KubernetesKind.pod,
        name: 'api-pod',
        uid: 'replacement-uid',
        owners: [],
      ),
    );
    expect(find.text('pod-uid'), findsNothing);
    expect(find.text('选择一个资源查看详情'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('resource-replacement-uid')));
    await tester.pumpAndSettle();
    expect(find.text('replacement-uid'), findsOneWidget);
  });

  testWidgets('reopens saved width and disclosure using the desktop layout', (
    tester,
  ) async {
    const channel = MethodChannel('fixture/kubernetes_layout');
    Map<String, Object?>? preferences;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'save') {
        preferences = Map<String, Object?>.from(call.arguments as Map);
      }
      return call.method == 'load' ? {'preferences': preferences} : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final first = DesktopLayout(channel: channel);
    await showBrowser(tester, layout: first);
    final list = find.byKey(const ValueKey('kubernetes-inventory-list'));
    expect(tester.getSize(list).width, 340);
    await tester.tap(find.byKey(const ValueKey('namespace-alpha-uid')));
    await tester.pumpAndSettle();
    first.setListWidth('kubernetes', 470);
    await tester.pumpAndSettle();
    expect(find.text('api-pod'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    first.dispose();
    final second = DesktopLayout(channel: channel);
    addTearDown(second.dispose);
    await second.restore();
    await showBrowser(tester, layout: second);
    expect(tester.getSize(list).width, 470);
    expect(find.text('api-pod'), findsNothing);
    second.reset();
    await tester.pumpAndSettle();
    expect(tester.getSize(list).width, 340);
    expect(find.text('api-pod'), findsOneWidget);
  });

  testWidgets('shows a namespace read failure distinctly from no matches', (
    tester,
  ) async {
    await showBrowser(tester, errors: const {'beta-uid': '读取清单失败'});
    await tester.enterText(find.byType(TextField), 'nothing-matches');
    await tester.pumpAndSettle();
    expect(find.text('读取清单失败'), findsOneWidget);
    expect(find.text('没有匹配的资源'), findsNothing);
  });

  testWidgets('groups Pods by namespace and shows the selected owner', (
    tester,
  ) async {
    await showBrowser(tester);
    expect(find.text('alpha'), findsOneWidget);
    expect(find.text('beta'), findsOneWidget);
    expect(find.text('api-pod'), findsOneWidget);
    expect(find.text('worker-pod'), findsOneWidget);
    expect(find.text('api-service'), findsNothing);
    expect(find.textContaining('待识别'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('resource-pod-uid')));
    await tester.pumpAndSettle();
    expect(find.text('ReplicaSet api-rs'), findsOneWidget);
    expect(find.text('pod-uid'), findsOneWidget);
    expect(find.textContaining('工作区 · /工程/'), findsWidgets);
    await tester.tap(find.text('Services'));
    await tester.pumpAndSettle();
    expect(find.text('api-service'), findsOneWidget);
    expect(find.text('api-pod'), findsNothing);
  });

  testWidgets('namespace reports whether its resources are expanded', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await showBrowser(tester);
    final namespace = find.byKey(const ValueKey('namespace-alpha-uid'));
    expect(tester.getSemantics(namespace).label, contains('已展开'));
    expect(
      tester
          .getSemantics(namespace)
          .getSemanticsData()
          .flagsCollection
          .isExpanded,
      ui.Tristate.isTrue,
    );
    await tester.tap(namespace);
    await tester.pumpAndSettle();
    expect(tester.getSemantics(namespace).label, contains('已收起'));
    expect(
      tester
          .getSemantics(namespace)
          .getSemanticsData()
          .flagsCollection
          .isExpanded,
      ui.Tristate.isFalse,
    );
    semantics.dispose();
  });

  testWidgets('filters grouped resources without changing ownership', (
    tester,
  ) async {
    await showBrowser(tester);
    await tester.enterText(find.byType(TextField), 'worker');
    await tester.pumpAndSettle();
    expect(find.text('beta'), findsOneWidget);
    expect(find.text('worker-pod'), findsOneWidget);
    expect(find.text('alpha'), findsNothing);
    await tester.enterText(find.byType(TextField), 'not-present');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的资源'), findsOneWidget);
  });

  testWidgets('search reveals a match in a collapsed namespace', (
    tester,
  ) async {
    await showBrowser(tester);
    await tester.tap(find.byKey(const ValueKey('namespace-alpha-uid')));
    await tester.pumpAndSettle();
    expect(find.text('api-pod'), findsNothing);

    final search = find.byType(TextField);
    await tester.enterText(search, ' API-POD ');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('namespace-alpha-uid')), findsOneWidget);
    expect(find.text('api-pod'), findsOneWidget);
    expect(find.text('worker-pod'), findsNothing);
    expect(find.text('api-service'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('namespace-alpha-uid')));
    await tester.pumpAndSettle();
    expect(find.text('api-pod'), findsNothing);
    await tester.enterText(search, 'api');
    await tester.pumpAndSettle();
    expect(find.text('api-pod'), findsOneWidget);

    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(find.text('api-pod'), findsNothing);
    expect(find.text('worker-pod'), findsOneWidget);
  });

  testWidgets('Tab reaches namespace and resource with Space and Return', (
    tester,
  ) async {
    await showBrowser(tester);
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();

    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    await press(LogicalKeyboardKey.tab);
    await press(LogicalKeyboardKey.space);
    expect(find.text('api-pod'), findsNothing);
    await press(LogicalKeyboardKey.enter);
    expect(find.text('api-pod'), findsOneWidget);

    await press(LogicalKeyboardKey.tab);
    await press(LogicalKeyboardKey.space);
    expect(find.text('ReplicaSet api-rs'), findsOneWidget);
    await press(LogicalKeyboardKey.tab);
    await press(LogicalKeyboardKey.tab);
    await press(LogicalKeyboardKey.enter);
    expect(find.text('worker-uid'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('resource states pair semantic dots with visible labels', (
    tester,
  ) async {
    await showBrowser(
      tester,
      extraPods: const [
        KubernetesResource(
          kind: KubernetesKind.pod,
          name: 'terminating-pod',
          uid: 'terminating-uid',
          phase: 'Running',
          terminating: true,
          owners: [],
        ),
        KubernetesResource(
          kind: KubernetesKind.pod,
          name: 'unknown-pod',
          uid: 'unknown-uid',
          owners: [],
        ),
      ],
    );
    final scheme = Theme.of(tester.element(find.text('api-pod'))).colorScheme;
    for (final (uid, label, color) in [
      ('pod-uid', 'Pod · Running · 就绪', GcmColors.stateRunning),
      ('worker-uid', 'Pod · Failed · 未就绪 · 历史 Pod · 待识别', scheme.error),
      ('terminating-uid', 'Pod · Running · 正在终止', GcmColors.stateTransition),
      ('unknown-uid', 'Pod · 状态未知', scheme.onSurfaceVariant),
    ]) {
      final tile = find.byKey(ValueKey('resource-$uid'));
      expect(
        find.descendant(of: tile, matching: find.text(label)),
        findsOneWidget,
      );
      final dot = find.descendant(
        of: tile,
        matching: find.byKey(const Key('state-dot')),
      );
      expect(dot, findsOneWidget);
      expect(
        (tester.widget<Container>(dot).decoration as BoxDecoration).color,
        color,
      );
    }
  });

  testWidgets('narrow enlarged text opens and returns from details', (
    tester,
  ) async {
    await showBrowser(tester, size: const Size(640, 580), scale: 2);
    await tester.tap(find.byKey(const ValueKey('resource-pod-uid')));
    await tester.pumpAndSettle();
    expect(find.text('返回资源列表'), findsOneWidget);
    expect(find.text('ReplicaSet api-rs'), findsOneWidget);
    await tester.tap(find.text('返回资源列表'));
    await tester.pumpAndSettle();
    expect(find.text('worker-pod'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

ContainerSnapshotInfo _runtime(String id, String name, String podUid) =>
    ContainerSnapshotInfo(
      id: id,
      image: 'fixture:1',
      state: ContainerState.running,
      labels: {
        'io.kubernetes.pod.uid': podUid,
        'io.kubernetes.pod.namespace': 'alpha',
        'io.kubernetes.pod.name': 'recovered',
        'io.kubernetes.container.name': name,
      },
      networks: const [],
      createdAt: null,
      startedAt: null,
      initCommand: '',
      initArguments: const [],
      environment: const [],
      publishedPorts: const [],
      stopSignal: '',
      rawConfiguration: {
        'docker': {'Id': id},
      },
    );

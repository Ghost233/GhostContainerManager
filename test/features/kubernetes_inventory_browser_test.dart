import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/kubernetes/kubernetes_inventory_browser.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/ui/colors.dart';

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
              'alpha-uid': const [pod, service],
              'beta-uid': [failed, ...extraPods],
            },
            pending: const {},
            errors: const {},
            selectedNamespace: null,
            onSelectNamespace: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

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
    await tester.tap(find.text('alpha'));
    await tester.pumpAndSettle();
    expect(find.text('api-pod'), findsNothing);

    final search = find.byType(TextField);
    await tester.enterText(search, ' API-POD ');
    await tester.pumpAndSettle();
    expect(find.text('alpha'), findsOneWidget);
    expect(find.text('api-pod'), findsOneWidget);
    expect(find.text('worker-pod'), findsNothing);
    expect(find.text('api-service'), findsNothing);

    await tester.tap(find.text('alpha'));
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

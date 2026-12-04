import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/kubernetes/kubernetes_inventory_browser.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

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
            resources: const {
              'alpha-uid': [pod, service],
              'beta-uid': [failed],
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

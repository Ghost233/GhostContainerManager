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

  testWidgets(
    'shows only supported tabs per kind and fetches logs/events/YAML lazily with Secret redaction',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final session = _InteractiveK8sSession();
      final k8sService = KubernetesService(open: () async => session);
      addTearDown(k8sService.dispose);
      String? openedContainer;

      const deploy = KubernetesResource(
        kind: KubernetesKind.deployment,
        name: 'web',
        uid: 'deploy-uid',
        ready: true,
        owners: [],
      );
      const multiPod = KubernetesResource(
        kind: KubernetesKind.pod,
        name: 'web-pod',
        uid: 'web-pod-uid',
        phase: 'Running',
        ready: true,
        owners: [
          KubernetesOwnerReference(
            apiVersion: 'apps/v1',
            kind: 'Deployment',
            name: 'web',
            uid: 'deploy-uid',
            controller: true,
          ),
        ],
        containers: [
          KubernetesContainer(
            name: 'app',
            state: 'Running',
            id: 'docker://app-cid',
          ),
          KubernetesContainer(name: 'sidecar', state: 'Running'),
        ],
      );
      const secret = KubernetesResource(
        kind: KubernetesKind.secret,
        name: 'db-secret',
        uid: 'secret-uid',
        owners: [],
      );
      const cm = KubernetesResource(
        kind: KubernetesKind.configMap,
        name: 'app-config',
        uid: 'cm-uid',
        owners: [],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KubernetesInventoryBrowser(
              namespaces: const [alpha],
              resources: const {
                'alpha-uid': [deploy, multiPod, service, secret, cm],
              },
              pending: const {},
              errors: const {},
              selectedNamespace: null,
              onSelectNamespace: (_) {},
              service: k8sService,
              targetId: 'cluster-1',
              onOpenContainer: (id) => openedContainer = id,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Deployment: 概览, 实例, 事件, YAML/详情 (no 日志).
      await tester.tap(find.byKey(const ValueKey('resource-deploy-uid')));
      await tester.pumpAndSettle();
      expect(find.text('概览'), findsOneWidget);
      expect(find.text('实例'), findsOneWidget);
      expect(find.text('事件'), findsOneWidget);
      expect(find.text('YAML/详情'), findsOneWidget);
      expect(find.text('日志'), findsNothing);
      expect(session.reads, isEmpty);

      // Navigate to Pod via 实例 tab.
      await tester.tap(find.text('实例'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('web-pod').last);
      await tester.pumpAndSettle();

      // Pod: 概览, 日志, 事件, YAML/详情 (no 实例).
      expect(find.text('日志'), findsOneWidget);
      expect(find.text('实例'), findsNothing);

      // Jump to Docker container from Pod overview.
      await tester.tap(find.text('在容器中打开'));
      await tester.pumpAndSettle();
      expect(openedContainer, 'app-cid');

      // Pod logs tab: reads lazily, switches container & searches.
      await tester.tap(find.text('日志'));
      await tester.pumpAndSettle();
      expect(find.text('hello from app'), findsOneWidget);
      expect(find.text('noise line'), findsOneWidget);
      expect(session.logPaths.single, contains('container=app'));
      expect(session.logPaths.single, contains('tailLines=200'));

      await tester.enterText(find.widgetWithText(TextField, '搜索日志'), 'hello');
      await tester.pumpAndSettle();
      expect(find.text('hello from app'), findsOneWidget);
      expect(find.text('noise line'), findsNothing);

      // Events tab filters out events with a mismatched UID.
      await tester.tap(find.text('事件'));
      await tester.pumpAndSettle();
      expect(find.text('Normal · Started'), findsOneWidget);
      expect(find.text('Warning · StaleEvent'), findsNothing);

      // Extended kind filter -> Secret -> YAML stays redacted.
      await tester.tap(find.byKey(const Key('kubernetes-kind-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Secret').last, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('resource-secret-uid')), findsOneWidget);
      expect(find.byKey(const ValueKey('resource-cm-uid')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('resource-secret-uid')));
      await tester.pumpAndSettle();
      expect(find.text('日志'), findsNothing);
      expect(find.text('实例'), findsNothing);
      await tester.tap(find.text('YAML/详情'));
      await tester.pumpAndSettle();
      expect(find.textContaining('[REDACTED]'), findsOneWidget);
      expect(find.textContaining('super-secret-value'), findsNothing);
      expect(find.textContaining('脱敏保护'), findsOneWidget);
    },
  );

  testWidgets(
    'supports restart, scale, delete with UID/rv preconditions, disables in kube-system, and cleans terminal pods',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final session = _InteractiveK8sSession();
      final k8sService = KubernetesService(open: () async => session);
      addTearDown(k8sService.dispose);
      var refreshes = 0;

      const systemNs = KubernetesNamespace(
        'kube-system',
        'kube-system-uid',
        'Active',
        KubernetesOwnership.public(),
      );
      final verifiedSystemNs = KubernetesNamespace(
        systemNs.name,
        systemNs.uid,
        systemNs.phase,
        (await k8sService.listNamespaces()).namespaces
            .firstWhere((n) => n.name == 'kube-system')
            .ownership,
      );
      const deploy = KubernetesResource(
        kind: KubernetesKind.deployment,
        name: 'web',
        uid: 'deploy-uid',
        ready: true,
        owners: [],
      );
      const sysPod = KubernetesResource(
        kind: KubernetesKind.pod,
        name: 'coredns',
        uid: 'coredns-uid',
        phase: 'Running',
        ready: true,
        owners: [],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: KubernetesInventoryBrowser(
              namespaces: [alpha, verifiedSystemNs],
              resources: const {
                'alpha-uid': [deploy],
                'kube-system-uid': [sysPod],
              },
              pending: const {},
              errors: const {},
              selectedNamespace: null,
              onSelectNamespace: (_) {},
              service: k8sService,
              targetId: 'cluster-1',
              onRefresh: () async => refreshes++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // System namespace resource has Delete disabled.
      await tester.tap(find.byKey(const ValueKey('resource-coredns-uid')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '删除'))
            .onPressed,
        isNull,
      );

      // Restart with cancel autofocus.
      await tester.tap(find.byKey(const ValueKey('resource-deploy-uid')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OutlinedButton, '重启'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
            .autofocus,
        isTrue,
      );
      await tester.tap(find.text('确认重启'));
      await tester.pumpAndSettle();
      expect(session.patches, hasLength(1));
      expect(session.patches.single['metadata']['uid'], 'deploy-uid');
      expect(session.patches.single['metadata']['resourceVersion'], '42');
      expect(refreshes, 1);

      // Scale workload dialog.
      await tester.tap(find.widgetWithText(OutlinedButton, '扩缩容'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
            .autofocus,
        isTrue,
      );
      await tester.enterText(find.widgetWithText(TextFormField, '目标副本数'), '3');
      await tester.tap(find.text('确认调整'));
      await tester.pumpAndSettle();
      expect(session.patches.last['spec']['replicas'], 3);
      expect(refreshes, 2);

      // Delete resource with precondition.
      await tester.tap(find.widgetWithText(OutlinedButton, '删除'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
            .autofocus,
        isTrue,
      );
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(session.deleted, contains(('deploy-uid', '42')));
      expect(refreshes, 3);

      // Namespace terminal pod cleanup preview + confirm.
      await tester.tap(find.byKey(const ValueKey('namespace-alpha-uid')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OutlinedButton, '清理终态 Pod'));
      await tester.pumpAndSettle();
      expect(find.text('done-pod'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
            .autofocus,
        isTrue,
      );
      await tester.tap(find.text('确认清理（1）'));
      await tester.pumpAndSettle();
      expect(session.deleted, contains(('done-pod-uid', '9')));
      expect(refreshes, 4);
    },
  );
}

class _InteractiveK8sSession
    implements KubernetesLogSession, KubernetesResourceManageSession {
  final reads = <String>[];
  final logPaths = <String>[];
  final patches = <Map<String, dynamic>>[];
  final deleted = <(String, String)>[];

  @override
  KubernetesTarget get target => KubernetesTarget(
    context: 'fixture',
    server: Uri.parse('https://127.0.0.1:6443'),
    id: 'cluster-1',
  );

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    reads.add(uri.path);
    return switch (uri.path) {
      '/api/v1/namespaces' => {
        'metadata': <String, dynamic>{},
        'items': [
          {
            'metadata': {'name': 'alpha', 'uid': 'alpha-uid'},
            'status': {'phase': 'Active'},
          },
          {
            'metadata': {'name': 'kube-system', 'uid': 'kube-system-uid'},
            'status': {'phase': 'Active'},
          },
        ],
      },
      '/api/v1/namespaces/alpha' => {
        'metadata': {'name': 'alpha', 'uid': 'alpha-uid'},
        'status': {'phase': 'Active'},
      },
      '/api/v1/namespaces/alpha/pods' => {
        'metadata': <String, dynamic>{},
        'items': [
          {
            'metadata': {
              'name': 'done-pod',
              'namespace': 'alpha',
              'uid': 'done-pod-uid',
              'resourceVersion': '9',
            },
            'status': {'phase': 'Succeeded'},
          },
        ],
      },
      '/api/v1/namespaces/alpha/pods/web-pod' => {
        'apiVersion': 'v1',
        'kind': 'Pod',
        'metadata': {
          'name': 'web-pod',
          'namespace': 'alpha',
          'uid': 'web-pod-uid',
          'resourceVersion': '7',
        },
        'status': {'phase': 'Running'},
      },
      '/apis/apps/v1/namespaces/alpha/deployments/web' => {
        'apiVersion': 'apps/v1',
        'kind': 'Deployment',
        'metadata': {
          'name': 'web',
          'namespace': 'alpha',
          'uid': 'deploy-uid',
          'resourceVersion': '42',
        },
        'spec': {'replicas': 1},
      },
      '/api/v1/namespaces/alpha/secrets/db-secret' => {
        'apiVersion': 'v1',
        'kind': 'Secret',
        'metadata': {
          'name': 'db-secret',
          'namespace': 'alpha',
          'uid': 'secret-uid',
          'resourceVersion': '5',
        },
        'data': {'password': 'super-secret-value'},
      },
      '/api/v1/namespaces/alpha/events' => {
        'metadata': <String, dynamic>{},
        'items': [
          {
            'type': 'Normal',
            'reason': 'Started',
            'message': 'Container started',
            'lastTimestamp': '2026-12-18T02:00:00Z',
            'involvedObject': {
              'kind': 'Pod',
              'name': 'web-pod',
              'uid': 'web-pod-uid',
            },
          },
          {
            'type': 'Warning',
            'reason': 'StaleEvent',
            'message': 'From older pod UID',
            'lastTimestamp': '2026-12-18T01:00:00Z',
            'involvedObject': {
              'kind': 'Pod',
              'name': 'web-pod',
              'uid': 'other-uid',
            },
          },
        ],
      },
      _ => throw StateError('Unexpected read $path'),
    };
  }

  @override
  Future<String> readLog(String path) async {
    logPaths.add(path);
    return 'hello from app\nnoise line';
  }

  @override
  Future<Map<String, dynamic>> patchResource(
    String path,
    Map<String, dynamic> body,
  ) async {
    patches.add(body);
    return {
      'apiVersion': 'apps/v1',
      'kind': 'Deployment',
      'metadata': {
        'name': 'web',
        'namespace': 'alpha',
        'uid': 'deploy-uid',
        'resourceVersion': '43',
      },
      'spec': {'replicas': body['spec']?['replicas'] ?? 1},
    };
  }

  @override
  Future<void> deleteResourceObject(
    String path,
    String uid,
    String resourceVersion, {
    String propagationPolicy = 'Background',
  }) async {
    deleted.add((uid, resourceVersion));
  }

  @override
  void close() {}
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

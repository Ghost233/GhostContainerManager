import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/app/refresh_scope.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/containers/container_detail.dart';
import 'package:ghost_container_manager/features/containers/containers_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/container_models.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/resource_events.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/ui/colors.dart';
import 'package:ghost_container_manager/ui/components.dart';

/// 与 test/services/container_service_test.dart 相同的 1.6.0 快照形态。
Map<String, Object?> snapshotPayload({
  required String id,
  String image = 'docker.io/library/nginx:latest',
  String status = 'running',
  Map<String, String> labels = const {},
  String? ip = '192.168.64.3/24',
  String? startedAt = '2026-10-20T08:00:05Z',
}) {
  return <String, Object?>{
    'configuration': <String, Object?>{
      'id': id,
      'image': <String, Object?>{'reference': image},
      'labels': labels,
      'creationDate': '2026-10-20T08:00:00Z',
      'stopSignal': 'SIGTERM',
      'initProcess': <String, Object?>{
        'executable': '/sbin/init',
        'arguments': <String>['--serve'],
        'environment': <String>['A=1', 'B=2'],
      },
      'publishedPorts': <Object?>[
        <String, Object?>{
          'hostAddress': '0.0.0.0',
          'hostPort': 8080,
          'containerPort': 80,
          'proto': 'tcp',
        },
      ],
    },
    'status': status,
    'networks': ip == null
        ? <Object?>[]
        : <Object?>[
            <String, Object?>{
              'network': 'default',
              'hostname': id,
              'ipv4Address': ip,
              'ipv4Gateway': '192.168.64.1/24',
            },
          ],
    'startedDate': startedAt,
  };
}

Map<String, Object?> imagePayload(String reference) => <String, Object?>{
  'reference': reference,
  'digest':
      'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
  'mediaType': 'application/vnd.oci.image.index.v1+json',
  'sizeBytes': 1024,
  'createdAt': '2026-10-20T08:00:00Z',
};

Future<void> _expandStopped(WidgetTester tester) async {
  await tester.tap(find.text('已停止容器'));
  await tester.pumpAndSettle();
}

Future<void> _selectLocalImage(WidgetTester tester, String reference) async {
  await tester.tap(find.byKey(const Key('create-image-field')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(reference).last);
  await tester.pumpAndSettle();
}

Future<(FakeContainerBridge, ContainerService)> _pumpPage(
  WidgetTester tester,
  FakeContainerBridge fake, {
  ValueNotifier<String?>? selectContainerId,
  ValueNotifier<String?>? runImageRequest,
}) async {
  final readiness = ReadinessController(
    systemService: SystemService(bridge: fake),
    bridge: fake,
  );
  await readiness.refresh();
  final service = ContainerService(bridge: fake);
  addTearDown(service.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ContainersPage(
          service: service,
          controller: readiness,
          onOpenRuntime: () {},
          managePolling: true,
          selectContainerId: selectContainerId,
          runImageRequest: runImageRequest,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (fake, service);
}

FakeContainerBridge _twoContainers() {
  return FakeContainerBridge()
    ..images = <Map<String, Object?>>[
      imagePayload('docker.io/library/nginx:latest'),
      imagePayload('docker.io/library/redis:7'),
    ]
    ..containers = [
      snapshotPayload(
        id: 'web-frontend',
        labels: const {'com.ghost233.project': 'web'},
      ),
      snapshotPayload(
        id: 'cache',
        image: 'docker.io/library/redis:7',
        status: 'stopped',
        startedAt: null,
      ),
    ];
}

class _StreamingLogsBridge extends FakeContainerBridge {
  final StreamController<BridgeLogEvent> logsController =
      StreamController<BridgeLogEvent>();

  @override
  Stream<BridgeLogEvent> containerLogs(String id, {int? tail}) =>
      logsController.stream;
}

Map<String, Object?> _dockerSnapshot(
  String name,
  String id, {
  String status = 'running',
  int exitCode = 0,
  Map<String, String> labels = const {},
}) {
  final row = snapshotPayload(id: name, status: status, labels: labels);
  (row['configuration']! as Map<String, Object?>)['docker'] = {
    'Id': id,
    'State': {
      'Status': status == 'stopped' ? 'exited' : status,
      'ExitCode': exitCode,
    },
  };
  return row;
}

void main() {
  testWidgets('确认后尚未刷新时删除仍提交旧原生 ID', (tester) async {
    final fake = FakeContainerBridge()
      ..containers = [
        _dockerSnapshot('same-name', 'old-native', status: 'stopped'),
      ];
    final (_, service) = await _pumpPage(tester, fake);
    await _expandStopped(tester);
    await tester.tap(find.byKey(const Key('container-actions-old-native')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    fake.containers = [
      _dockerSnapshot('same-name', 'new-native', status: 'stopped'),
    ];
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(fake.calls.where((call) => call.startsWith('containerDelete:')), [
      'containerDelete:old-native force=false',
    ]);
    await service.refresh();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('container-row-new-native')), findsOneWidget);
  });

  testWidgets('同名替换清除旧选择，刷新保留待确认弹窗且删除不会作用到替代对象', (tester) async {
    final fake = FakeContainerBridge()
      ..containers = [
        _dockerSnapshot('same-name', 'old-native', status: 'stopped'),
      ];
    final (_, service) = await _pumpPage(tester, fake);
    await tester.tap(find.byTooltip('搜索容器'));
    await tester.pumpAndSettle();
    final search = find.byType(TextField);
    await tester.enterText(search, 'same-name');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('container-row-old-native')));
    await tester.pumpAndSettle();
    expect(find.text('old-native'), findsOneWidget);
    await tester.enterText(search, 'does not match');
    await tester.pumpAndSettle();
    expect(find.byType(ContainerDetailView), findsNothing);
    await tester.enterText(search, 'same-name');
    await tester.pumpAndSettle();
    expect(find.byType(ContainerDetailView), findsNothing);
    await tester.tap(find.byKey(const Key('container-row-old-native')));
    await tester.pumpAndSettle();
    Future<void> openDelete() async {
      await tester.tap(find.byKey(const Key('container-actions-old-native')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
    }

    await openDelete();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(fake.deleteCalls, 0);
    await openDelete();
    fake.containers = [
      _dockerSnapshot('same-name', 'new-native', status: 'stopped'),
    ];
    await service.refresh();
    await tester.pumpAndSettle();
    expect(find.text('删除容器'), findsOneWidget);
    expect(find.byType(ContainerDetailView), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(fake.deleteCalls, 0);
    expect(find.byKey(const Key('container-row-new-native')), findsOneWidget);
    expect(find.text('容器已变化，请重新选择'), findsOneWidget);
  });

  testWidgets('行尾启动把原生身份交给现有服务', (tester) async {
    final fake = FakeContainerBridge()
      ..containers = [
        _dockerSnapshot('cache', 'native-cache', status: 'stopped'),
      ];
    await _pumpPage(tester, fake);
    await _expandStopped(tester);
    await tester.tap(find.byTooltip('启动 cache'));
    await tester.pumpAndSettle();
    expect(fake.calls, contains('containerStart:native-cache'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.byKey(const Key('container-status-native-cache')),
      findsOneWidget,
    );
    expect(find.text('运行中'), findsOneWidget);
  });

  testWidgets('停止分区保留异常，Kubernetes 分组可键盘展开和查看原始容器', (tester) async {
    final failed = _dockerSnapshot(
      'pod-worker',
      'native-pod',
      status: 'stopped',
      exitCode: 2,
      labels: {
        'io.kubernetes.pod.uid': 'pod-uid',
        'io.kubernetes.pod.namespace': 'workspace',
      },
    );
    final fake = FakeContainerBridge()
      ..containers = [
        failed,
        failed,
        _dockerSnapshot('quiet-cache', 'normal', status: 'stopped'),
      ];
    await _pumpPage(tester, fake);
    expect(find.text('quiet-cache'), findsNothing);
    expect(find.byKey(const Key('container-row-native-pod')), findsOneWidget);
    expect(find.textContaining('异常退出'), findsOneWidget);
    Focus.of(tester.element(find.text('Kubernetes'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('container-row-native-pod')), findsNothing);
    expect(find.text('1 异常或未知'), findsNWidgets(2));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.tap(find.text('pod-worker'));
    await tester.pumpAndSettle();
    expect(find.text('保护依据'), findsOneWidget);
    expect(find.text('pod-uid'), findsOneWidget);
    expect(find.text('终端'), findsNothing);
    Focus.of(tester.element(find.text('日志'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(fake.calls, contains('containerLogs:native-pod'));
    await tester.tap(find.byTooltip('容器视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原始容器'));
    await tester.pumpAndSettle();
    expect(find.text('Kubernetes'), findsNothing);
    expect(find.byKey(const Key('container-row-native-pod')), findsOneWidget);
    expect(find.text('quiet-cache'), findsOneWidget);
  });

  testWidgets('列表连接错误与空态可区分，恢复后仍继续轮询', (tester) async {
    final fake = FakeContainerBridge()..containerListThrows = true;
    await _pumpPage(tester, fake);
    expect(find.text('容器列表加载失败'), findsOneWidget);
    expect(find.text('暂无容器'), findsNothing);
    fake.containerListThrows = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('暂无容器'), findsOneWidget);
    fake.containerListThrows = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('容器列表加载失败'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('停止区初始收起，键盘搜索呈现命中的 Compose 父级', (tester) async {
    final fake = _twoContainers();
    fake.containers[1] = snapshotPayload(
      id: 'cache',
      image: 'redis:7',
      status: 'stopped',
      labels: const {'com.docker.compose.project': 'demo-stack'},
    );
    await _pumpPage(tester, fake);
    expect(find.text('cache'), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    tester.testTextInput.enterText('redis');
    await tester.pumpAndSettle();
    expect(find.text('demo-stack'), findsOneWidget);
    expect(find.text('cache'), findsOneWidget);
  });

  testWidgets('列表：名称/镜像/状态/端口齐全，com.ghost233.* 带「本应用创建」标记', (tester) async {
    await _pumpPage(tester, _twoContainers());

    await _expandStopped(tester);
    expect(find.text('web-frontend'), findsOneWidget);
    expect(find.text('cache'), findsOneWidget);
    const runningSecondary = 'nginx:latest · 8080→80';
    expect(find.text(runningSecondary), findsOneWidget);
    expect(find.text('redis:7 · 8080→80'), findsOneWidget);
    expect(find.byType(StateDot), findsNWidgets(2));
    expect(find.text('本应用创建'), findsOneWidget); // 仅 web-frontend
    expect(find.text('1 运行中 / 共 2'), findsOneWidget);
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('已停止'), findsOneWidget);

    final rowContext = tester.element(find.text(runningSecondary));
    final secondaryStyle = tester
        .widget<Text>(find.text(runningSecondary))
        .style;
    expect(
      secondaryStyle?.fontSize,
      Theme.of(rowContext).textTheme.bodySmall?.fontSize,
    );
    expect(secondaryStyle?.color, GcmColors.textSecondary(rowContext));
    final statusStyle = tester
        .widget<Text>(find.byKey(const Key('container-status-web-frontend')))
        .style;
    expect(statusStyle?.color, GcmColors.stateColorOf(rowContext, 'running'));
    final row = find.ancestor(
      of: find.text('web-frontend'),
      matching: find.byType(InkWell),
    );
    expect(tester.getSize(row.first).height, greaterThanOrEqualTo(56));
  });

  testWidgets('搜索过滤列表', (tester) async {
    await _pumpPage(tester, _twoContainers());

    await tester.tap(find.byTooltip('搜索容器'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'redis');
    await tester.pumpAndSettle();

    expect(find.text('cache'), findsOneWidget);
    expect(find.text('web-frontend'), findsNothing);
  });

  testWidgets('点选容器 → 概览显示配置，统计分段显示指标', (tester) async {
    await _pumpPage(tester, _twoContainers());

    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();

    // 宽屏（800x600 >= 720）隐藏返回按钮。
    expect(find.byTooltip('返回容器列表'), findsNothing);
    // 标签页 + 概览卡片标题（卡片化后「概览」同时是 Tab 与 SectionCard 标题）。
    expect(find.text('概览'), findsNWidgets(2));
    expect(find.text('日志'), findsOneWidget);
    // 滚动详情列表让网络/进程卡进入视口（ListView 懒构建）。
    final detailList = find.descendant(
      of: find.byType(ContainerDetailView),
      matching: find.byType(ListView),
    );
    await tester.scrollUntilVisible(
      find.text('default'),
      100,
      scrollable: find
          .descendant(of: detailList, matching: find.byType(Scrollable))
          .first,
    );
    expect(find.text('192.168.64.1'), findsOneWidget);
    expect(find.text('default'), findsOneWidget);
    expect(find.text('192.168.64.3'), findsOneWidget);
    expect(find.textContaining('/sbin/init --serve'), findsOneWidget);
    await tester.tap(find.text('统计'));
    await tester.pumpAndSettle();
    // stats 字段始终可见；实时采样到达后由空态切换为图表。
    expect(find.text('资源占用'), findsOneWidget);
    final hasChartPanels = find.text('CPU').evaluate().isNotEmpty;
    final hasStatsEmpty = find.textContaining('暂无统计数据').evaluate().isNotEmpty;
    expect(hasChartPanels || hasStatsEmpty, isTrue);
    if (hasChartPanels) expect(find.text('内存'), findsOneWidget);
  });

  testWidgets('三栏：选中保留列表与详情，再点同一行返回详情空态', (tester) async {
    await _pumpPage(tester, _twoContainers());

    const listPaneKey = Key('containers-list-pane');
    expect(find.byKey(listPaneKey), findsOneWidget);
    expect(tester.getSize(find.byKey(listPaneKey)).width, 340);
    expect(find.text('选择一个容器查看详情'), findsOneWidget);
    expect(find.byType(ContainerDetailView), findsNothing);

    await tester.tap(find.byKey(const Key('container-row-web-frontend')));
    await tester.pumpAndSettle();

    expect(find.byType(ContainerDetailView), findsOneWidget);
    expect(find.text('已停止容器'), findsOneWidget);
    expect(find.text('选择一个容器查看详情'), findsNothing);
    expect(tester.getSize(find.byKey(listPaneKey)).width, 340);

    await tester.tap(find.byKey(const Key('container-row-web-frontend')));
    await tester.pumpAndSettle();

    expect(find.byType(ContainerDetailView), findsNothing);
    expect(find.text('选择一个容器查看详情'), findsOneWidget);
    expect(find.text('web-frontend'), findsOneWidget);
  });

  testWidgets('已停止容器统计：stats 图表空态提示', (tester) async {
    final (fake, _) = await _pumpPage(tester, _twoContainers());
    fake.statsFailures['cache'] = 'container "cache" not running';

    await _expandStopped(tester);
    await tester.tap(find.text('cache'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('统计'));
    await tester.pumpAndSettle();

    // 无 stats 历史 → 图表空态（停止容器无采样）。
    expect(find.textContaining('暂无统计数据'), findsOneWidget);
  });

  testWidgets('stats 图表固定完整时间窗并显示 X 轴刻度', (tester) async {
    final (_, service) = await _pumpPage(tester, _twoContainers());
    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('统计'));
    await tester.pumpAndSettle();
    for (
      var attempt = 0;
      attempt < 4 && service.statsHistoryFor('web-frontend').length < 2;
      attempt++
    ) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      service.statsHistoryFor('web-frontend').length,
      greaterThanOrEqualTo(2),
    );

    final detailList = find.descendant(
      of: find.byType(ContainerDetailView),
      matching: find.byType(ListView),
    );
    await tester.drag(detailList, const Offset(0, -2000));
    await tester.pumpAndSettle();
    await tester.drag(detailList, const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(find.byType(LineChart), findsWidgets);

    LineChartData chartData() =>
        tester.widgetList<LineChart>(find.byType(LineChart)).first.data;
    expect(
      chartData().maxX - chartData().minX,
      const Duration(minutes: 5).inMilliseconds,
    );
    expect(chartData().titlesData.bottomTitles.sideTitles.showTitles, isTrue);
    expect(
      chartData().titlesData.bottomTitles.sideTitles.interval,
      const Duration(minutes: 2).inMilliseconds,
    );

    await tester.tap(find.byKey(const Key('stats-window-15m')));
    await tester.pump();
    expect(
      chartData().maxX - chartData().minX,
      const Duration(minutes: 15).inMilliseconds,
    );
    expect(
      chartData().titlesData.bottomTitles.sideTitles.interval,
      const Duration(minutes: 5).inMilliseconds,
    );
  });

  testWidgets('日志标签页：stdio/boot 双源实时滚动，eof 收尾', (tester) async {
    final fake = _twoContainers()
      ..logResponses['web-frontend'] = [
        BridgeLogEvent.data(
          source: 'stdio',
          bytes: utf8.encode('listening on :80\nready\n'),
        ),
        BridgeLogEvent.data(source: 'boot', bytes: utf8.encode('vm started\n')),
        const BridgeLogEvent.eof(),
      ];
    await _pumpPage(tester, fake);

    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日志'));
    await tester.pumpAndSettle();

    expect(find.text('listening on :80'), findsOneWidget);
    expect(find.text('ready'), findsOneWidget);
    expect(find.text('[boot] vm started'), findsOneWidget);
    expect(find.text('— 日志流已结束 —'), findsOneWidget);
  });

  testWidgets('日志流错误以错误色行呈现', (tester) async {
    final fake = _twoContainers()
      ..logResponses['web-frontend'] = [
        const BridgeLogEvent.error('xpc log handle lost'),
      ];
    await _pumpPage(tester, fake);

    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日志'));
    await tester.pumpAndSettle();

    expect(find.text('日志流错误：xpc log handle lost'), findsOneWidget);
  });

  testWidgets('空态：无容器时显示空态文案', (tester) async {
    await _pumpPage(tester, FakeContainerBridge());

    expect(find.text('暂无容器'), findsOneWidget);
  });

  testWidgets('运行时未启动：统一占位（D8 全局态）', (tester) async {
    final fake = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: '',
      );
    await _pumpPage(tester, fake);

    expect(find.text('运行时未就绪，容器暂不可用'), findsOneWidget);
    expect(find.text('打开引导检查'), findsOneWidget);
  });

  testWidgets('列表加载失败：错误态 + 重试恢复', (tester) async {
    final fake = _twoContainers()..containerListThrows = true;
    await _pumpPage(tester, fake);

    expect(find.text('容器列表加载失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    fake.containerListThrows = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('web-frontend'), findsOneWidget);
  });

  testWidgets('外部删除选中容器后自动退回列表', (tester) async {
    final (fake, service) = await _pumpPage(tester, _twoContainers());

    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    expect(find.byType(ContainerDetailView), findsOneWidget);

    // 模拟外部删除 + 一次轮询刷新（快照流更新驱动 UI）
    fake.containers = [
      snapshotPayload(
        id: 'cache',
        image: 'docker.io/library/redis:7',
        status: 'stopped',
        startedAt: null,
      ),
    ];
    await service.refresh();
    await tester.pumpAndSettle();

    expect(find.byType(ContainerDetailView), findsNothing);
    expect(find.text('web-frontend'), findsNothing);
    expect(find.text('已停止容器'), findsOneWidget);
  });

  testWidgets('空态主操作打开创建表单并创建容器', (tester) async {
    final (fake, _) = await _pumpPage(
      tester,
      FakeContainerBridge()
        ..images = [imagePayload('docker.io/library/nginx:latest')],
    );

    expect(find.text('暂无容器'), findsOneWidget);
    await tester.tap(find.byKey(const Key('empty-create-container-button')));
    await tester.pumpAndSettle();
    expect(find.text('新建容器'), findsWidgets);

    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();
    expect(find.text('请选择本地镜像'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('create-name-field')),
      'new-api',
    );
    await _selectLocalImage(tester, 'docker.io/library/nginx:latest');
    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();

    expect(fake.createRequests.single['id'], 'new-api');
    expect(
      fake.createRequests.single['image'],
      'docker.io/library/nginx:latest',
    );
    expect(find.text('new-api'), findsOneWidget);
    expect(find.text('已停止'), findsOneWidget);
  });

  testWidgets('创建表单支持挂载、标签、逐行环境与带引号命令', (tester) async {
    final (fake, _) = await _pumpPage(tester, _twoContainers());

    await tester.tap(find.byKey(const Key('create-container-button')));
    await tester.pumpAndSettle();
    await _selectLocalImage(tester, 'docker.io/library/nginx:latest');
    await tester.enterText(
      find.byKey(const Key('create-name-field')),
      'extended-api',
    );
    await tester.enterText(
      find.byKey(const Key('create-ports-field')),
      '8080:80,0:81',
    );
    await tester.pump();
    expect(find.textContaining('第 2 个端口无效'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('create-ports-field')),
      '8080:80,8443:443/udp',
    );
    await tester.ensureVisible(find.text('高级'));
    await tester.tap(find.text('高级'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('create-command-field')),
      '"/bin/sh" -c "echo hello world" \'tail -f\'',
    );
    await tester.enterText(
      find.byKey(const Key('create-env-field')),
      'A=1,B=2\nC=3',
    );
    await tester.ensureVisible(find.byKey(const Key('create-mounts-field')));
    await tester.enterText(
      find.byKey(const Key('create-mounts-field')),
      '/tmp/data:/data:ro\n/tmp/logs:/logs',
    );
    await tester.ensureVisible(find.byKey(const Key('create-labels-field')));
    await tester.enterText(
      find.byKey(const Key('create-labels-field')),
      'com.example.role=web\ncom.example.tier=frontend',
    );

    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();

    final request = fake.createRequests.single;
    expect(request['image'], 'docker.io/library/nginx:latest');
    expect(request['ports'], ['8080:80', '8443:443/udp']);
    expect(request['env'], ['A=1,B=2', 'C=3']);
    expect(request['command'], [
      '/bin/sh',
      '-c',
      'echo hello world',
      'tail -f',
    ]);
    expect(request['mounts'], [
      {'source': '/tmp/data', 'target': '/data', 'readonly': true},
      {'source': '/tmp/logs', 'target': '/logs', 'readonly': false},
    ]);
    expect(request['labels'], {
      'com.example.role': 'web',
      'com.example.tier': 'frontend',
    });
  });

  testWidgets('创建中原生调用未返回时弹窗保持打开并显示加载态', (tester) async {
    final fake = _twoContainers()..createGate = Completer<void>();
    await _pumpPage(tester, fake);

    await tester.tap(find.byKey(const Key('create-container-button')));
    await tester.pumpAndSettle();
    await _selectLocalImage(tester, 'docker.io/library/nginx:latest');
    await tester.enterText(
      find.byKey(const Key('create-name-field')),
      'pending-api',
    );
    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('新建容器'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );

    fake.createGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('新建容器'), findsNothing);
    expect(find.text('pending-api'), findsOneWidget);
  });

  testWidgets('启动和重启均有确认弹窗并经过 Service', (tester) async {
    final (fake, _) = await _pumpPage(tester, _twoContainers());

    await _expandStopped(tester);
    await tester.tap(find.byKey(const Key('container-actions-cache')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动'));
    await tester.pumpAndSettle();
    expect(find.text('启动容器'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is SizedBox && widget.width == 480,
      ),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(FilledButton, '启动'));
    await tester.pumpAndSettle();
    expect(fake.startCalls, 1);

    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重启'));
    await tester.pumpAndSettle();
    expect(find.text('重启容器'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '重启'));
    await tester.pumpAndSettle();
    expect(fake.stopCalls, 1);
    expect(fake.startCalls, 2);
  });

  testWidgets('停止确认后立即呈现合成态，完成后回到原生停止态', (tester) async {
    final fake = _twoContainers()..stopGate = Completer<void>();
    await _pumpPage(tester, fake);

    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    expect(find.text('停止容器'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '停止'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('停止中'), findsOneWidget);
    final stoppingContext = tester.element(find.text('停止中'));
    expect(
      tester.widget<Text>(find.text('停止中')).style?.color,
      GcmColors.stateColorOf(stoppingContext, 'stopping'),
    );
    expect(
      find.byWidgetPredicate(
        (widget) => widget is StateDot && widget.state == 'stopping',
      ),
      findsOneWidget,
    );
    final menu = tester.widget<PopupMenuButton<String>>(
      find.byKey(const Key('container-actions-web-frontend')),
    );
    expect(menu.enabled, isFalse);
    final rowSpinner = find.descendant(
      of: find.byKey(const Key('container-actions-web-frontend')),
      matching: find.byType(CircularProgressIndicator),
    );
    expect(rowSpinner, findsOneWidget);
    expect(tester.getSize(rowSpinner), const Size(16, 16));
    expect(tester.widget<CircularProgressIndicator>(rowSpinner).strokeWidth, 2);

    fake.stopGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('停止中'), findsNothing);
    expect(find.text('已停止容器'), findsOneWidget);
  });

  testWidgets('详情停止操作显示 spinner 并禁止重复操作', (tester) async {
    final fake = _twoContainers()..stopGate = Completer<void>();
    await _pumpPage(tester, fake);
    await tester.tap(find.byKey(const Key('container-row-web-frontend')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byKey(const Key('container-detail-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('停止容器'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(FilledButton, '停止'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    final button = tester.widget<IconButton>(
      find.byKey(const Key('container-detail-toggle')),
    );
    expect(button.onPressed, isNull);
    expect(find.text('停止中'), findsWidgets);
    final spinner = find.descendant(
      of: find.byKey(const Key('container-detail-toggle')),
      matching: find.byType(CircularProgressIndicator),
    );
    expect(spinner, findsOneWidget);
    expect(tester.getSize(spinner), const Size(16, 16));
    expect(tester.widget<CircularProgressIndicator>(spinner).strokeWidth, 2);

    fake.stopGate!.complete();
    await tester.pumpAndSettle();
    expect(spinner, findsNothing);
  });

  testWidgets('停止等待超时只提示，后台操作仍继续', (tester) async {
    final fake = _twoContainers()..stopGate = Completer<void>();
    await _pumpPage(tester, fake);

    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '停止'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));

    expect(find.textContaining('后台停止操作仍会继续'), findsOneWidget);
    expect(find.text('停止中'), findsOneWidget);
    expect(fake.stopCalls, 1);

    fake.stopGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('停止中'), findsNothing);
    expect(find.text('已停止容器'), findsOneWidget);
  });

  testWidgets('删除运行中容器：force 默认不勾，勾选确认后才执行', (tester) async {
    final (fake, _) = await _pumpPage(tester, _twoContainers());

    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.text('删除容器'), findsOneWidget);
    final checkbox = tester.widget<CheckboxListTile>(
      find.byType(CheckboxListTile),
    );
    expect(checkbox.value, isFalse);
    final disabledDelete = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '删除'),
    );
    expect(disabledDelete.onPressed, isNull);
    expect(fake.deleteCalls, 0);

    await tester.tap(find.text('强制停止并删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();

    expect(fake.deleteCalls, 1);
    expect(find.text('web-frontend'), findsNothing);
  });

  testWidgets('终端：一次性命令展示 stdout、stderr、退出码与截断标记', (tester) async {
    final fake = _twoContainers()
      ..execResult = const BridgeExecResult(
        exitCode: 23,
        stdout: 'hello from stdout',
        stderr: 'warning from stderr',
        stdoutTruncated: true,
        stderrTruncated: true,
      );
    await _pumpPage(tester, fake);
    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('终端'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('container-terminal-command')),
      'printf "hello world"',
    );
    await tester.tap(find.byKey(const Key('container-terminal-run')));
    await tester.pumpAndSettle();

    expect(fake.execRequests.single, <String, Object?>{
      'id': 'web-frontend',
      'command': <String>['printf', 'hello world'],
      'env': <String>[],
      'workdir': null,
      'user': null,
      'timeoutSeconds': 60,
    });
    expect(find.text('退出码 23'), findsOneWidget);
    expect(find.text('hello from stdout'), findsOneWidget);
    expect(find.text('warning from stderr'), findsOneWidget);
    expect(find.textContaining('stdout 已截断至 64 KiB'), findsOneWidget);
    expect(find.textContaining('stderr 已截断至 64 KiB'), findsOneWidget);
  });

  testWidgets('终端：Service 错误在执行区展示且允许重试', (tester) async {
    final fake = _twoContainers()
      ..writeFailures['exec:web-frontend'] = 'exec permission denied';
    await _pumpPage(tester, fake);
    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('终端'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('container-terminal-command')),
      'id -u',
    );
    await tester.tap(find.byKey(const Key('container-terminal-run')));
    await tester.pumpAndSettle();

    expect(find.textContaining('执行失败：'), findsOneWidget);
    expect(
      find.textContaining('Permission denied during exec'),
      findsOneWidget,
    );
    expect(find.textContaining('PERMISSION_DENIED'), findsOneWidget);
    final run = tester.widget<FilledButton>(
      find.byKey(const Key('container-terminal-run')),
    );
    expect(run.onPressed, isNotNull);
  });

  testWidgets('日志跟随平滑滚动，用户上滚后新增日志不抢滚动位置', (tester) async {
    final fake = _StreamingLogsBridge();
    final service = ContainerService(bridge: fake);
    addTearDown(service.dispose);
    addTearDown(fake.logsController.close);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 240,
            child: ContainerLogTab(service: service, containerId: 'web'),
          ),
        ),
      ),
    );

    fake.logsController.add(
      BridgeLogEvent.data(
        source: 'stdio',
        bytes: utf8.encode(
          List.generate(200, (index) => 'line-$index').join('\n'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    final scroll = tester.widget<ListView>(find.byType(ListView)).controller!;
    expect(scroll.position.maxScrollExtent, greaterThan(0));
    expect(scroll.position.pixels, lessThan(scroll.position.maxScrollExtent));

    await tester.pump(const Duration(milliseconds: 100));
    expect(scroll.position.pixels, greaterThan(0));
    expect(scroll.position.pixels, lessThan(scroll.position.maxScrollExtent));
    await tester.pump(const Duration(milliseconds: 150));
    expect(
      scroll.position.pixels,
      closeTo(scroll.position.maxScrollExtent, 0.01),
    );

    await tester.drag(find.byType(ListView), const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(find.text('回到底部'), findsOneWidget);
    final pausedPixels = scroll.position.pixels;
    fake.logsController.add(
      BridgeLogEvent.data(
        source: 'stdio',
        bytes: utf8.encode(
          List.generate(20, (index) => 'paused-$index').join('\n'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 250));
    expect(scroll.position.pixels, closeTo(pausedPixels, 0.01));
  });

  testWidgets('日志视图只保留尾部 5000 行', (tester) async {
    final fake = _twoContainers()
      ..logResponses['web-frontend'] = [
        BridgeLogEvent.data(
          source: 'stdio',
          bytes: utf8.encode(
            List.generate(5005, (index) => 'line-$index').join('\n'),
          ),
        ),
      ];
    await _pumpPage(tester, fake);
    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日志'));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();

    final list = tester.widget<ListView>(
      find.descendant(
        of: find.byType(ContainerDetailView),
        matching: find.byType(ListView),
      ),
    );
    final delegate = list.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 5000);
    expect(find.text('line-4'), findsNothing);
    expect(find.text('line-5004'), findsOneWidget);
  });

  testWidgets('支持暂停/恢复、重命名、发送信号(kill)、清理已停止容器与取消默认聚焦', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = _twoContainers()
      ..containerPruneResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Deleted Containers:\ncache\n\nTotal reclaimed space: 12MB\n',
        stderr: '',
      );
    await _pumpPage(tester, fake);

    // Pause.
    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('暂停'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(FilledButton, '暂停'));
    await tester.pumpAndSettle();
    expect(fake.calls, contains('containerPause:web-frontend'));
    expect(find.text('已暂停'), findsOneWidget);

    // Unpause.
    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '恢复'));
    await tester.pumpAndSettle();
    expect(fake.calls, contains('containerUnpause:web-frontend'));

    // Kill with custom signal.
    await tester.tap(find.byKey(const Key('container-actions-web-frontend')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('发送信号 (kill)'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'SIGTERM'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '发送信号'));
    await tester.pumpAndSettle();
    expect(fake.calls, contains('containerKill:web-frontend signal=TERM'));

    // Rename.
    await _expandStopped(tester);
    await tester.tap(find.byKey(const Key('container-actions-cache')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('rename-container-field')),
      'cache-new',
    );
    await tester.tap(find.widgetWithText(FilledButton, '重命名'));
    await tester.pumpAndSettle();
    expect(fake.calls, contains('containerRename:cache:cache-new'));
    expect(find.text('cache-new'), findsOneWidget);

    // Prune stopped containers.
    await tester.tap(find.byKey(const Key('containers-toolbar-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清理已停止容器'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(FilledButton, '确认清理'));
    await tester.pumpAndSettle();
    expect(fake.containerPruneRequests, hasLength(1));
  });

  testWidgets('多选模式仅允许未受保护的独立容器并列出确认清单', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = FakeContainerBridge()
      ..containers = [
        snapshotPayload(id: 'solo-a', status: 'running'),
        snapshotPayload(
          id: 'compose-web',
          labels: const {'com.docker.compose.project': 'shop'},
        ),
        snapshotPayload(
          id: 'k8s-pod',
          labels: const {'io.kubernetes.pod.uid': 'uid-1'},
        ),
      ];
    await _pumpPage(tester, fake);

    await tester.tap(find.byKey(const Key('containers-toolbar-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量选择'));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<Checkbox>(find.byKey(const Key('container-batch-solo-a')))
          .onChanged,
      isNotNull,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const Key('container-batch-compose-web')),
          )
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<Checkbox>(find.byKey(const Key('container-batch-k8s-pod')))
          .onChanged,
      isNull,
    );

    await tester.tap(find.byKey(const Key('container-batch-solo-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '停止'));
    await tester.pumpAndSettle();
    expect(find.textContaining('solo-a'), findsWidgets);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(FilledButton, '停止 (1)'));
    await tester.pumpAndSettle();
    expect(fake.stopCalls, 1);
  });

  testWidgets('终端支持 workdir/user/env/timeout 与 ↑/↓ 历史命令', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = _twoContainers();
    await _pumpPage(tester, fake);
    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('终端'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('container-terminal-options')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('container-terminal-workdir')),
      '/srv',
    );
    await tester.enterText(
      find.byKey(const Key('container-terminal-user')),
      '1000:1000',
    );
    await tester.enterText(
      find.byKey(const Key('container-terminal-timeout')),
      '15',
    );
    await tester.enterText(
      find.byKey(const Key('container-terminal-env')),
      'FOO=bar\nNUM=1',
    );
    await tester.enterText(
      find.byKey(const Key('container-terminal-command')),
      'echo one',
    );
    await tester.tap(find.byKey(const Key('container-terminal-run')));
    await tester.pumpAndSettle();

    expect(fake.execRequests.single, {
      'id': 'web-frontend',
      'command': ['echo', 'one'],
      'env': ['FOO=bar', 'NUM=1'],
      'workdir': '/srv',
      'user': '1000:1000',
      'timeoutSeconds': 15,
    });

    await tester.enterText(
      find.byKey(const Key('container-terminal-command')),
      'draft',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester
          .widget<TextField>(
            find.byKey(const Key('container-terminal-command')),
          )
          .controller!
          .text,
      'echo one',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      tester
          .widget<TextField>(
            find.byKey(const Key('container-terminal-command')),
          )
          .controller!
          .text,
      'draft',
    );
  });

  testWidgets('支持挂载标签页、Inspect top/diff 以及跨页 select/runImage 请求', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final payload = snapshotPayload(id: 'web-frontend');
    (payload['configuration']! as Map<String, Object?>)['mounts'] = [
      {'type': 'bind', 'source': '/tmp/site', 'destination': '/var/www'},
    ];
    final fake = FakeContainerBridge()
      ..images = [imagePayload('docker.io/library/nginx:latest')]
      ..containers = [payload]
      ..containerTopResults['web-frontend'] = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'PID USER COMMAND\n1 root nginx\n',
        stderr: '',
      )
      ..containerDiffResults['web-frontend'] = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'A /tmp/added.txt\nC /etc/nginx.conf\n',
        stderr: '',
      );
    final selectReq = ValueNotifier<String?>(null);
    final runReq = ValueNotifier<String?>(null);
    addTearDown(selectReq.dispose);
    addTearDown(runReq.dispose);
    await _pumpPage(
      tester,
      fake,
      selectContainerId: selectReq,
      runImageRequest: runReq,
    );

    selectReq.value = 'web-frontend';
    await tester.pumpAndSettle();
    expect(find.byType(ContainerDetailView), findsOneWidget);

    await tester.tap(find.text('挂载'));
    await tester.pumpAndSettle();
    expect(find.text('/tmp/site'), findsOneWidget);
    expect(find.byTooltip('在访达中显示'), findsOneWidget);

    await tester.tap(find.text('Inspect'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('进程 (top)'));
    await tester.pumpAndSettle();
    expect(find.text('nginx'), findsOneWidget);

    await tester.tap(find.text('文件变更 (diff)'));
    await tester.pumpAndSettle();
    expect(find.text('/tmp/added.txt'), findsOneWidget);

    runReq.value = 'docker.io/library/nginx:latest';
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('新建容器'), findsOneWidget);
  });

  testWidgets('新建容器在高级折叠状态下遇到非法引号显示内联错误而非抛异常', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = FakeContainerBridge()
      ..images = [imagePayload('docker.io/library/nginx:latest')];
    await _pumpPage(tester, fake);

    await tester.tap(find.byTooltip('新建容器').first);
    await tester.pumpAndSettle();
    await _selectLocalImage(tester, 'docker.io/library/nginx:latest');
    await tester.enterText(find.byKey(const Key('create-name-field')), 'bad-q');

    // Expand 高级, enter malformed command, collapse 高级 again, then submit.
    await tester.tap(find.text('高级'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('create-command-field')),
      'echo "unterminated',
    );
    await tester.tap(find.text('高级'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('新建容器'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('引号'), findsOneWidget);
  });

  testWidgets('ContainerLogTab 按 active 取消/重启日志流、容忍流错误并安全高亮 \\u0130', (
    tester,
  ) async {
    final controllers = <StreamController<BridgeLogEvent>>[];
    var cancelledCount = 0;
    final bridge = _StreamLogBridge(() {
      final controller = StreamController<BridgeLogEvent>(
        onCancel: () => cancelledCount++,
      );
      controllers.add(controller);
      return controller.stream;
    });
    final service = ContainerService(bridge: bridge);
    addTearDown(service.dispose);
    addTearDown(() async {
      for (final controller in controllers) {
        if (!controller.isClosed) await controller.close();
      }
    });

    Widget buildTab(bool active) => MaterialApp(
      theme: GcmColors.desktopTheme(Brightness.light, null),
      home: Scaffold(
        body: ContainerLogTab(
          service: service,
          containerId: 'web-1',
          active: active,
        ),
      ),
    );

    await tester.pumpWidget(buildTab(true));
    await tester.pump();
    expect(controllers, hasLength(1));

    // Turkish dotted capital I changes UTF-16 length when lowercased.
    controllers[0].add(
      BridgeLogEvent.data(
        source: 'stdout',
        bytes: utf8.encode('\u0130\u0130\u0130needle\n'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 150));
    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '搜索日志',
      ),
      'needle',
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Stream error is surfaced gracefully without uncaught exception.
    controllers[0].addError(StateError('log stream failed'));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Switching inactive cancels stream; switching active starts a new one.
    await tester.pumpWidget(buildTab(false));
    await tester.pump();
    expect(cancelledCount, 1);

    await tester.pumpWidget(buildTab(true));
    await tester.pump();
    expect(controllers, hasLength(2));
  });

  testWidgets('ContainerLogTab 在 TickerMode 禁用时取消日志流，重新启用后恢复', (tester) async {
    final controllers = <StreamController<BridgeLogEvent>>[];
    var cancelledCount = 0;
    final bridge = _StreamLogBridge(() {
      final controller = StreamController<BridgeLogEvent>(
        onCancel: () => cancelledCount++,
      );
      controllers.add(controller);
      return controller.stream;
    });
    final service = ContainerService(bridge: bridge);
    addTearDown(service.dispose);
    addTearDown(() async {
      for (final controller in controllers) {
        if (!controller.isClosed) await controller.close();
      }
    });

    Widget buildTab(bool tickerEnabled) => MaterialApp(
      theme: GcmColors.desktopTheme(Brightness.light, null),
      home: TickerMode(
        enabled: tickerEnabled,
        child: Scaffold(
          body: ContainerLogTab(
            service: service,
            containerId: 'web-1',
            active: true,
          ),
        ),
      ),
    );

    await tester.pumpWidget(buildTab(false));
    await tester.pump();
    expect(controllers, isEmpty);

    await tester.pumpWidget(buildTab(true));
    await tester.pump();
    expect(controllers, hasLength(1));

    await tester.pumpWidget(buildTab(false));
    await tester.pump();
    expect(cancelledCount, 1);

    await tester.pumpWidget(buildTab(true));
    await tester.pump();
    expect(controllers, hasLength(2));
  });

  testWidgets('ContainerDetailView 统计流随 TickerMode 与标签暂停并保留已采样点，切容器时重置', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final bridge = _twoContainers();
    final service = _TrackingStatsContainerService(bridge: bridge);
    addTearDown(service.dispose);

    Widget buildDetail({
      required String containerId,
      required bool tickerEnabled,
    }) => MaterialApp(
      theme: GcmColors.desktopTheme(Brightness.light, null),
      home: TickerMode(
        enabled: tickerEnabled,
        child: Scaffold(
          body: ContainerDetailView(
            service: service,
            containerId: containerId,
            initialTab: 1,
            onBack: () {},
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      buildDetail(containerId: 'web-frontend', tickerEnabled: true),
    );
    await tester.pumpAndSettle();
    expect(service.setTargets, contains('web-frontend'));
    expect(service.activeStatsListeners, 1);

    final sample = ContainerStatsSample(
      timestamp: DateTime.now().subtract(const Duration(seconds: 1)),
      cpuPercent: 42.5,
      memoryBytes: 64 * 1024 * 1024,
    );
    service.emitStats([sample]);
    await tester.pump();
    await tester.pump();
    expect(find.text('42.5%'), findsWidgets);

    // Offscreen route (TickerMode false) cancels subscription & clears target.
    await tester.pumpWidget(
      buildDetail(containerId: 'web-frontend', tickerEnabled: false),
    );
    await tester.pump();
    await tester.pump();
    expect(service.activeStatsListeners, 0);
    expect(service.clearedTargets, contains('web-frontend'));

    // Returning re-subscribes without clearing already-collected points.
    await tester.pumpWidget(
      buildDetail(containerId: 'web-frontend', tickerEnabled: true),
    );
    await tester.pump();
    await tester.pump();
    expect(service.activeStatsListeners, 1);
    expect(find.text('42.5%'), findsWidgets);

    // Switching detail tab cancels subscription; returning keeps points.
    await tester.tap(find.text('概览'));
    await tester.pump();
    await tester.pump();
    expect(service.activeStatsListeners, 0);
    await tester.tap(find.text('统计'));
    await tester.pump();
    await tester.pump();
    expect(service.activeStatsListeners, 1);
    expect(find.text('42.5%'), findsWidgets);

    // Switching containerId clears old points and restarts subscription.
    final prevListenCount = service.statsListenCount;
    await tester.pumpWidget(
      buildDetail(containerId: 'cache', tickerEnabled: true),
    );
    await tester.pump();
    expect(service.statsListenCount, greaterThan(prevListenCount));
    expect(service.activeStatsListeners, 1);
    expect(find.text('42.5%'), findsNothing);
  });

  testWidgets('容器搜索框在 IME 组合输入时按 Escape 透传且不关闭搜索', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final bridge = _twoContainers();
    final service = ContainerService(bridge: bridge);
    addTearDown(service.dispose);
    final readiness = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    addTearDown(readiness.dispose);
    await readiness.refresh();
    var parentSawEscapeDown = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: GcmColors.desktopTheme(Brightness.light, null),
        home: Focus(
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              parentSawEscapeDown++;
            }
            return KeyEventResult.ignored;
          },
          child: Scaffold(
            body: ContainersPage(
              service: service,
              controller: readiness,
              onOpenRuntime: () {},
              managePolling: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('搜索容器'));
    await tester.pumpAndSettle();
    final searchField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '名称、镜像或目录',
    );
    expect(searchField, findsOneWidget);
    final controller = tester.widget<TextField>(searchField).controller!;
    controller.value = const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(parentSawEscapeDown, 1);
    expect(searchField, findsOneWidget);

    controller.value = const TextEditingValue(
      text: '你',
      selection: TextSelection.collapsed(offset: 1),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(parentSawEscapeDown, 1);
    expect(searchField, findsNothing);
  });

  testWidgets('ContainerDetailView 仅在统计标签激活时设置 statsTarget，切走即清理', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final bridge = _twoContainers();
    final service = _TrackingStatsContainerService(bridge: bridge);
    addTearDown(service.dispose);
    final readiness = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    await readiness.refresh();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContainersPage(
            service: service,
            controller: readiness,
            onOpenRuntime: () {},
            managePolling: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('web-frontend'));
    await tester.pumpAndSettle();
    expect(service.setTargets.whereType<String>(), isEmpty);

    await tester.tap(find.text('统计'));
    await tester.pump();
    expect(service.setTargets, contains('web-frontend'));

    await tester.tap(find.text('概览'));
    await tester.pump();
    expect(service.clearedTargets, contains('web-frontend'));
  });

  testWidgets('批量选择跳过折叠隐藏的已停止容器，搜索变化时裁剪已选项', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = FakeContainerBridge()
      ..images = [imagePayload('docker.io/library/nginx:latest')]
      ..containers = [
        snapshotPayload(id: 'alpha-run'),
        snapshotPayload(id: 'beta-run'),
        snapshotPayload(id: 'gamma-stop', status: 'stopped', startedAt: null),
      ];
    await _pumpPage(tester, fake);

    await tester.tap(find.byKey(const Key('containers-toolbar-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量选择'));
    await tester.pumpAndSettle();

    // Stopped section is collapsed by default: only 2 running containers selected.
    await tester.tap(find.text('全选可选'));
    await tester.pump();
    expect(find.text('已选 2 项'), findsOneWidget);

    // Filtering narrows selection to matching visible rows only.
    await tester.tap(find.byTooltip('搜索容器'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '名称、镜像或目录',
      ),
      'alpha',
    );
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
  });

  testWidgets('收到 projects/containers 刷新事件时重新加载目录归属并裁剪批量选择', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dockerId = 'a' * 64;
    final alpha = snapshotPayload(id: 'alpha-run');
    (alpha['configuration']! as Map<String, Object?>)['docker'] = {
      'Id': dockerId,
    };
    final fake = FakeContainerBridge()
      ..images = [imagePayload('docker.io/library/nginx:latest')]
      ..containers = [alpha, snapshotPayload(id: 'beta-run')];
    final readiness = ReadinessController(
      systemService: SystemService(bridge: fake),
      bridge: fake,
    );
    await readiness.refresh();
    addTearDown(readiness.dispose);
    final service = ContainerService(bridge: fake);
    addTearDown(service.dispose);
    final registry = _MutableOwnersRegistry();
    final bus = ResourceRefreshBus();
    addTearDown(bus.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: AppRefreshScope(
          bus: bus,
          child: Scaffold(
            body: ContainersPage(
              service: service,
              controller: readiness,
              directoryRegistry: registry,
              onOpenRuntime: () {},
              managePolling: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('containers-toolbar-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选可选'));
    await tester.pump();
    expect(find.text('已选 2 项'), findsOneWidget);

    // Register alpha-run to a directory and emit projects refresh.
    registry.owners = {dockerId: '/tmp/workspace'};
    bus.bump(ResourceDomain.projects);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
  });
}

class _MutableOwnersRegistry extends DirectoryRegistry {
  _MutableOwnersRegistry() : super(File('/nonexistent/gcm-test-registry.json'));
  Map<String, String> owners = const {};

  @override
  Future<Map<String, String>> containerOwners() async => owners;
}

class _StreamLogBridge extends FakeContainerBridge {
  _StreamLogBridge(this._factory);
  final Stream<BridgeLogEvent> Function() _factory;

  @override
  Stream<BridgeLogEvent> containerLogs(String id, {int? tail = 500}) =>
      _factory();
}

class _TrackingStatsContainerService extends ContainerService {
  _TrackingStatsContainerService({required super.bridge});
  final List<String?> setTargets = <String?>[];
  final List<String> clearedTargets = <String>[];
  final StreamController<List<ContainerStatsSample>> _trackedStats =
      StreamController<List<ContainerStatsSample>>.broadcast();
  int activeStatsListeners = 0;
  int statsListenCount = 0;
  List<ContainerStatsSample> _latestStats = const [];

  @override
  Stream<List<ContainerStatsSample>> get statsHistoryChanges =>
      Stream<List<ContainerStatsSample>>.multi((controller) {
        activeStatsListeners++;
        statsListenCount++;
        final sub = _trackedStats.stream.listen(
          controller.addSync,
          onError: controller.addErrorSync,
          onDone: controller.closeSync,
        );
        controller.onCancel = () {
          activeStatsListeners--;
          return sub.cancel();
        };
      });

  @override
  List<ContainerStatsSample> statsHistoryFor(String id) =>
      _latestStats.isEmpty ? super.statsHistoryFor(id) : _latestStats;

  void emitStats(List<ContainerStatsSample> samples) {
    _latestStats = samples;
    if (!_trackedStats.isClosed) _trackedStats.add(samples);
  }

  @override
  void setStatsTarget(String? id) {
    setTargets.add(id);
    _latestStats = const [];
    if (!_trackedStats.isClosed) _trackedStats.add(const []);
    super.setStatsTarget(id);
  }

  @override
  void clearStatsTarget(String id) {
    clearedTargets.add(id);
    _latestStats = const [];
    super.clearStatsTarget(id);
  }

  @override
  Future<void> dispose() async {
    await _trackedStats.close();
    await super.dispose();
  }
}

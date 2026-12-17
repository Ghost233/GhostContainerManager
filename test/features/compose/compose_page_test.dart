import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/compose/compose_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/ui/components.dart';

import '../../services/container_service_test.dart' show snapshotPayload;

class _PreviewService implements ProjectService {
  _PreviewService(this.path);
  final String path;
  @override
  Future<List<String>> registeredCleanupDirectories() async => [path];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BrowseService extends ComposeService {
  _BrowseService(FakeContainerBridge bridge)
    : super(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
        projectService: _PreviewService('/managed'),
      );
  String directoryIdentity = 'original';
  @override
  Future<List<ComposeBrowseProject>> listBrowseProjects() async => [
    ComposeBrowseProject(
      name: 'shop',
      identity: 'shop-id',
      managedDirectory: '/managed',
      directoryIdentity: directoryIdentity,
      services: const [],
    ),
  ];
}

class _DelayedConfigService extends ComposeService {
  _DelayedConfigService(FakeContainerBridge bridge)
    : super(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
      );
  final pending = Completer<Map<String, Object?>>();
  @override
  Future<List<ComposeBrowseProject>> listBrowseProjects() async => [
    ComposeBrowseProject(
      name: 'shop',
      identity: 'shop-id',
      managedDirectory: '/managed',
      source: ComposeProjectInput(files: ['/managed/compose.yaml']),
      services: const [],
    ),
  ];
  @override
  Future<Map<String, Object?>> effectiveConfig(ComposeProjectInput input) =>
      pending.future;
}

Future<ReadinessController> _readyReadiness(FakeContainerBridge fake) async {
  final controller = ReadinessController(
    systemService: SystemService(bridge: fake),
    bridge: fake,
  );
  await controller.refresh();
  return controller;
}

void main() {
  late FakeContainerBridge fake;
  late ComposeService composeService;

  setUp(() {
    fake = FakeContainerBridge();
    composeService = ComposeService(
      bridge: fake,
      containerService: ContainerService(bridge: fake),
    );
  });

  Future<void> pump(WidgetTester tester) async {
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ComposePage(
            service: composeService,
            controller: readiness,
            onOpenRuntime: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  test('refresh wraps non-GcmException failures', () async {
    fake.containers = [
      <String, Object?>{
        'configuration': <String, Object?>{
          'id': 7,
          'labels': {'com.docker.compose.project': 'shop'},
        },
      },
    ];
    final controller = ComposeController(service: composeService);
    addTearDown(controller.dispose);

    await controller.refresh();

    expect(controller.loading, isFalse);
    expect(
      controller.lastError,
      isA<GcmException>()
          .having((e) => e.code, 'code', GcmErrorCode.internal)
          .having((e) => e.message, 'message', '未预期的错误')
          .having((e) => e.cause, 'cause', isNotNull),
    );
  });

  test('run wraps non-GcmException failures', () async {
    fake.containers = [
      <String, Object?>{
        'configuration': <String, Object?>{
          'id': 7,
          'labels': {'com.docker.compose.project': 'shop'},
        },
      },
    ];
    final controller = ComposeController(service: composeService);
    addTearDown(controller.dispose);

    await controller.up(file: '/tmp/compose.yaml');

    expect(controller.running, isFalse);
    expect(
      controller.lastError,
      isA<GcmException>()
          .having((e) => e.code, 'code', GcmErrorCode.internal)
          .having((e) => e.message, 'message', '未预期的错误')
          .having((e) => e.cause, 'cause', isNotNull),
    );
  });

  testWidgets('选择 Compose 项目后可查看详情分段', (tester) async {
    fake.containers = [
      snapshotPayload(
        id: 'shop-web',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.service': 'web',
        },
      ),
    ];
    await pump(tester);
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    expect(find.text('概览'), findsOneWidget);
    expect(find.text('服务'), findsOneWidget);
    expect(find.text('日志'), findsOneWidget);
    expect(find.text('配置'), findsOneWidget);
  });

  testWidgets('刷新后丢弃先前的延迟配置结果', (tester) async {
    final service = _DelayedConfigService(fake);
    composeService = service;
    await pump(tester);
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('配置'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.tap(find.byTooltip('刷新'));
    await tester.pump();
    service.pending.complete({'old_result': 'must not appear'});
    await tester.pumpAndSettle();
    expect(find.textContaining('must not appear'), findsNothing);
  });

  testWidgets('筛选仍匹配时保留所选详情分段', (tester) async {
    fake.containers = [
      snapshotPayload(
        id: 'one',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.project.working_dir': '/long/path/shop',
          'com.docker.compose.project.config_files':
              '/long/path/shop/compose.yaml',
        },
      ),
    ];
    await pump(tester);
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('服务'));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, '搜索 Compose 项目'),
      '/long/path',
    );
    await tester.pump();
    expect(
      tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '服务')).selected,
      isTrue,
    );
    await tester.enterText(
      find.widgetWithText(TextField, '搜索 Compose 项目'),
      'no match',
    );
    await tester.pump();
    expect(find.text('选择 Compose 项目以查看详情'), findsOneWidget);
  });

  testWidgets('窄窗双倍文字的操作表单没有溢出', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(390, 800),
            textScaler: TextScaler.linear(2),
          ),
          child: Scaffold(
            body: ComposePage(
              service: composeService,
              controller: readiness,
              onOpenRuntime: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('未核实目录时 down 不执行', (tester) async {
    await pump(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'compose 文件绝对路径'),
      '/tmp/compose.yaml',
    );
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'down'))
          .onPressed,
      isNull,
    );
    expect(fake.calls.where((call) => call.contains(' down')), isEmpty);
  });

  testWidgets('已登记目录可打开释放预览，关闭不执行写入', (tester) async {
    composeService = _BrowseService(fake);
    await pump(tester);
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开管理目录释放预览'));
    await tester.pumpAndSettle();
    expect(find.text('工作区清理'), findsWidgets);
    expect(find.textContaining('/managed'), findsWidgets);
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();
    expect(fake.calls.where((call) => call.startsWith('composeRun')), isEmpty);
  });

  testWidgets('目录身份变更后拒绝打开释放预览', (tester) async {
    final service = _BrowseService(fake);
    composeService = service;
    await pump(tester);
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    service.directoryIdentity = 'replacement';
    await tester.tap(find.text('打开管理目录释放预览'));
    await tester.pumpAndSettle();
    expect(find.text('目录身份已变化，请刷新后重试。'), findsOneWidget);
    expect(find.text('工作区清理'), findsNothing);
    expect(fake.calls.where((call) => call.startsWith('composeRun')), isEmpty);
  });

  testWidgets('搜索同名项目后返回保留筛选和焦点', (tester) async {
    tester.view.physicalSize = const Size(600, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    fake.containers = [
      snapshotPayload(
        id: 'first',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.project.working_dir': '/parent/shop',
          'com.docker.compose.project.config_files':
              '/parent/shop/compose.yaml',
        },
      ),
      snapshotPayload(
        id: 'second',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.project.working_dir': '/parent/child/shop',
          'com.docker.compose.project.config_files':
              '/parent/child/shop/compose.yaml',
        },
      ),
    ];
    await pump(tester);
    final search = find.widgetWithText(TextField, '搜索 Compose 项目');
    await tester.enterText(search, '/parent/child');
    await tester.pump();
    expect(find.text('shop'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.textContaining('/parent/child/shop'), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).controller!.text, '/parent/child');
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
  });

  testWidgets('同尾长目录显示区分段并保留原生路径复制入口', (tester) async {
    const first = '/workspace/long-common-root/第一团队/测试环境/shared/shop';
    const second = '/workspace/long-common-root/第二团队/测试环境/shared/shop';
    fake.containers = [
      for (final (index, path) in [first, second].indexed)
        snapshotPayload(
          id: 'shop-$index',
          labels: {
            'com.docker.compose.project': 'shop',
            'com.docker.compose.project.working_dir': path,
            'com.docker.compose.project.config_files': '$path/compose.yaml',
          },
        ),
    ];
    await pump(tester);
    expect(find.text('…/第一团队/测试环境/shared/shop'), findsOneWidget);
    expect(find.text('…/第二团队/测试环境/shared/shop'), findsOneWidget);
    expect(find.byTooltip(first), findsOneWidget);
    expect(find.byKey(const Key('copy-value-$second')), findsOneWidget);
  });

  testWidgets('插件已装：项目列表 + up/down 表单，dry-run 透传计划输出', (tester) async {
    fake.containers = [
      snapshotPayload(
        id: 'shop-web',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.service': 'web',
        },
      ),
    ];
    fake.composeRunScript = [
      const BridgeCommandResult(
        exitCode: 0,
        stdout: 'plan: would create container shop-web',
        stderr: '',
      ),
    ];
    await pump(tester);

    expect(find.text('未检测到 compose 插件'), findsNothing);
    expect(find.text('shop'), findsOneWidget);
    expect(find.text('up / down'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'compose 文件绝对路径'),
      '/tmp/compose.yaml',
    );
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    await tester.ensureVisible(find.widgetWithText(FilledButton, 'up'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'up'));
    await tester.pumpAndSettle();

    expect(
      fake.calls,
      contains(
        'composeRun --file /tmp/compose.yaml --dry-run up --detach --pull missing',
      ),
    );
    await tester.scrollUntilVisible(
      find.text('插件输出'),
      200,
      scrollable: find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(find.text('插件输出'), findsOneWidget);
    expect(
      find.textContaining('would create container shop-web'),
      findsOneWidget,
    );
  });

  testWidgets('项目详情卡片化，服务状态点与容器标识可复制', (tester) async {
    fake.containers = [
      snapshotPayload(
        id: 'shop-web',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.service': 'web',
          'com.docker.compose.project.working_dir': '/tmp/shop',
          'com.docker.compose.project.config_files': '/tmp/shop/compose.yaml',
        },
      ),
      snapshotPayload(
        id: 'shop-db',
        status: 'stopped',
        labels: const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.service': 'db',
          'com.docker.compose.project.working_dir': '/tmp/shop',
          'com.docker.compose.project.config_files': '/tmp/shop/compose.yaml',
        },
      ),
    ];
    await pump(tester);

    expect(find.byType(SectionCard), findsOneWidget);
    expect(find.text('1/2 个服务运行中'), findsOneWidget);
    final servicesToggle = find.text('服务与容器');
    expect(servicesToggle, findsOneWidget);
    expect(find.byType(StateDot), findsNothing);

    await tester.tap(servicesToggle);
    await tester.pump();

    expect(find.byType(StateDot), findsNWidgets(2));
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('已停止'), findsOneWidget);
    expect(find.widgetWithText(CopyValue, 'shop-web'), findsOneWidget);
    expect(find.widgetWithText(CopyValue, 'shop-db'), findsOneWidget);
    final states = tester
        .widgetList<StateDot>(find.byType(StateDot))
        .map((dot) => dot.state)
        .toList();
    expect(states, ['running', 'stopped']);
  });

  testWidgets('插件缺失：安装引导 + 重新检测', (tester) async {
    fake.composeHelpResult = const BridgeCommandResult(
      exitCode: 1,
      stdout: '',
      stderr: 'Error: unknown command "compose"',
    );
    await pump(tester);

    expect(find.text('未检测到 compose 插件'), findsOneWidget);
    expect(
      find.textContaining(
        'brew install docker-compose && docker compose version',
      ),
      findsOneWidget,
    );
    expect(find.text('重新检测'), findsOneWidget);

    // 「重新检测」重新探测插件（composeHelp 再被调一次）。
    final before = fake.calls.where((c) => c == 'composeHelp').length;
    await tester.tap(find.text('重新检测'));
    await tester.pumpAndSettle();
    final after = fake.calls.where((c) => c == 'composeHelp').length;
    expect(after, greaterThan(before));
  });

  testWidgets('未就绪：全局未就绪占位，不出现 compose 表单', (tester) async {
    fake.binaryPath = null;
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ComposePage(
            service: composeService,
            controller: readiness,
            onOpenRuntime: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('打开引导检查'), findsOneWidget);
    expect(find.text('up / down'), findsNothing);
  });
}

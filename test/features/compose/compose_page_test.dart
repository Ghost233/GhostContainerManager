import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/compose/compose_dialogs.dart';
import 'package:ghost_container_manager/features/compose/compose_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/compose_event.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_models.dart';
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
  final pending = <Completer<Map<String, Object?>>>[];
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
  Future<Map<String, Object?>> effectiveConfig(ComposeProjectInput input) {
    final completer = Completer<Map<String, Object?>>();
    pending.add(completer);
    return completer.future;
  }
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
    expect(find.text('事件'), findsOneWidget);
    expect(find.text('任务'), findsOneWidget);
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
    expect(service.pending, hasLength(1));
    await tester.tap(find.byTooltip('刷新'));
    await tester.pump();
    expect(service.pending, hasLength(2));
    service.pending[0].complete({'old_result': 'must not appear'});
    await tester.pump();
    expect(find.textContaining('must not appear'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    service.pending[1].complete({'fresh_result': 'visible'});
    await tester.pumpAndSettle();
    expect(find.textContaining('must not appear'), findsNothing);
    expect(find.textContaining('visible'), findsOneWidget);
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
    expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 1);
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

  testWidgets('未核实目录时 down 需确认并提示风险，取消不执行', (tester) async {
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
    await tester.tap(find.byTooltip('停止并移除 (down)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未关联已核实的管理目录'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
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

  testWidgets('插件已装：up 选项弹窗支持多文件、envFiles、profiles 与 dry-run', (tester) async {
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

    await tester.tap(find.text('启动 Compose'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextFormField, 'compose 文件绝对路径'),
      '/tmp/compose.yaml\n/tmp/override.yaml',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'env 文件绝对路径（可选）'),
      '/tmp/.env',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Profiles（可选）'),
      'dev, debug',
    );
    final dryRunBox = find.text('dry-run（只打印计划，不改动资源）');
    await tester.ensureVisible(dryRunBox);
    await tester.tap(dryRunBox);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '执行 dry-run'));
    await tester.pumpAndSettle();

    expect(
      fake.calls,
      contains(
        'composeRun --file /tmp/compose.yaml --file /tmp/override.yaml '
        '--env-file /tmp/.env --profile dev --profile debug '
        '--dry-run up --detach --pull missing',
      ),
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
    expect(find.text('启动 Compose'), findsNothing);
  });

  test('parseComposeCommandArgs splits quoted tokens and rejects unclosed', () {
    expect(parseComposeCommandArgs('sh -c "echo hello world"'), [
      'sh',
      '-c',
      'echo hello world',
    ]);
    expect(parseComposeCommandArgs("python -c 'print(1)'"), [
      'python',
      '-c',
      'print(1)',
    ]);
    expect(parseComposeCommandArgs('echo "unterminated'), isNull);
  });

  testWidgets('托管项目支持逐服务 stop/logs/exec、配置校验、事件、任务与多服务确认', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final service = _ManagedComposeService(fake);
    composeService = service;
    await pump(tester);

    // Multi-service inline quick start asks confirmation with cancel autofocus.
    await tester.tap(find.byTooltip('启动项目'));
    await tester.pumpAndSettle();
    expect(find.text('确认启动 Compose 项目「shop」的全部 2 个服务？'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.text('确认启动'));
    await tester.pumpAndSettle();
    expect(service.upCalls, 1);

    // Open project details and inspect Services tab.
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('服务'));
    await tester.pumpAndSettle();

    // Stop service with confirmation.
    await tester.tap(find.widgetWithText(OutlinedButton, '停止').first);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.text('确认停止'));
    await tester.pumpAndSettle();
    expect(service.stoppedServices, ['web']);

    // Exec command on service.
    await tester.tap(find.widgetWithText(TextButton, '执行命令').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '命令参数'),
      'echo "hi compose"',
    );
    await tester.tap(find.widgetWithText(FilledButton, '执行'));
    await tester.pumpAndSettle();
    expect(find.text('exec-ok'), findsOneWidget);
    expect(service.execCommands.single, ['echo', 'hi compose']);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();

    // Jump to logs tab for service.
    await tester.tap(find.widgetWithText(TextButton, '查看日志').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('web log line'), findsOneWidget);

    // Config tab: validateConfig.
    await tester.tap(find.text('配置'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, '校验配置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('配置校验通过'), findsOneWidget);

    // Events tab: readEvents.
    await tester.tap(find.text('事件'));
    await tester.pumpAndSettle();
    expect(find.textContaining('start · web'), findsOneWidget);

    // Tasks tab: submit, refresh, cancel with confirmation.
    await tester.tap(find.text('任务'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '新建任务'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '命令参数（可选）'),
      'pytest -q',
    );
    await tester.tap(find.widgetWithText(FilledButton, '提交任务'));
    await tester.pumpAndSettle();
    expect(find.textContaining('gcm-task-1'), findsWidgets);

    await tester.tap(find.byTooltip('刷新任务状态'));
    await tester.pumpAndSettle();
    expect(find.text('running'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '取消任务'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.text('确认取消'));
    await tester.pumpAndSettle();
    expect(service.cancelledTasks, ['gcm-task-1']);
    expect(find.textContaining('exited'), findsOneWidget);

    // Confirm down with removeOrphans (removeVolumes defaults false).
    await tester.tap(find.widgetWithText(OutlinedButton, 'down'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同时移除孤立容器 (--remove-orphans)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认执行 down'));
    await tester.pumpAndSettle();
    final downCall = service.downProjectCalls.single;
    expect(downCall.files, ['/managed/compose.yaml']);
    expect(downCall.path, '/managed');
    expect(downCall.removeOrphans, isTrue);
    expect(downCall.removeVolumes, isFalse);
  });

  testWidgets('支持 build/pull/restart、down -v 警示确认以及 listTasks 枚举', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final service = _ManagedComposeService(fake)
      ..listedTasks = [
        {
          'taskId': 'gcm-task-running',
          'service': 'web',
          'project': 'shop',
          'state': 'running',
          'createdAt': '2026-12-17T10:00:00Z',
          'completed': false,
        },
        {
          'taskId': 'gcm-task-done',
          'service': 'db',
          'project': 'shop',
          'state': 'exited',
          'exitCode': 0,
          'createdAt': '2026-12-17T09:00:00Z',
          'completed': true,
        },
        {
          'taskId': 'gcm-task-other',
          'service': 'api',
          'project': 'other',
          'state': 'running',
          'completed': false,
        },
      ];
    composeService = service;
    await pump(tester);
    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();

    // Project build.
    await tester.tap(find.widgetWithText(OutlinedButton, '构建'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('不使用缓存 (--no-cache)'));
    await tester.tap(find.widgetWithText(FilledButton, '确认构建'));
    await tester.pumpAndSettle();
    final buildCall = service.buildCalls.single;
    expect(buildCall.services, isEmpty);
    expect(buildCall.noCache, isTrue);

    // Project pull.
    await tester.tap(find.widgetWithText(OutlinedButton, '拉取'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '确认拉取'));
    await tester.pumpAndSettle();
    expect(service.pullCalls, hasLength(1));

    // Project restart.
    await tester.tap(find.widgetWithText(OutlinedButton, '重启'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '确认重启'));
    await tester.pumpAndSettle();
    expect(service.restartCalls, hasLength(1));

    // Tasks tab shows listed tasks for this project only and toggles completed.
    await tester.tap(find.text('任务'));
    await tester.pumpAndSettle();
    expect(find.textContaining('gcm-task-running'), findsWidgets);
    expect(find.textContaining('gcm-task-done'), findsWidgets);
    expect(find.textContaining('gcm-task-other'), findsNothing);
    await tester.tap(find.byKey(const Key('compose-tasks-include-completed')));
    await tester.pumpAndSettle();
    expect(find.textContaining('gcm-task-done'), findsNothing);
    expect(find.textContaining('gcm-task-running'), findsWidgets);

    // Down with removeVolumes warning.
    await tester.tap(find.widgetWithText(OutlinedButton, 'down'));
    await tester.pumpAndSettle();
    final checkbox = tester.widget<CheckboxListTile>(
      find.byKey(const Key('compose-down-remove-volumes')),
    );
    expect(checkbox.value, isFalse);
    await tester.tap(find.byKey(const Key('compose-down-remove-volumes')));
    await tester.pumpAndSettle();
    expect(find.textContaining('将永久删除关联命名卷数据'), findsWidgets);
    expect(find.textContaining('高危警告'), findsOneWidget);
    await tester.tap(find.text('确认执行 down'));
    await tester.pumpAndSettle();
    expect(service.downProjectCalls.single.removeVolumes, isTrue);
  });

  testWidgets('窄窗详情内 IME 组合输入时按 Escape 透传且不返回列表，宽窗不吞 Escape', (tester) async {
    await tester.binding.setSurfaceSize(const Size(640, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final service = _ManagedComposeService(fake);
    composeService = service;
    final readiness = await _readyReadiness(fake);
    addTearDown(readiness.dispose);
    var parentSawEscapeDown = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Focus(
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              parentSawEscapeDown++;
            }
            return KeyEventResult.ignored;
          },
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

    await tester.tap(find.text('shop'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('任务'));
    await tester.pumpAndSettle();

    final lookupField = find.byType(TextField).first;
    await tester.tap(lookupField);
    await tester.pump();
    final controller = tester.widget<TextField>(lookupField).controller!;
    controller.value = const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(parentSawEscapeDown, 1);
    expect(find.widgetWithText(TextField, '搜索 Compose 项目'), findsNothing);

    controller.value = const TextEditingValue(
      text: '你',
      selection: TextSelection.collapsed(offset: 1),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(parentSawEscapeDown, 1);
    expect(find.widgetWithText(TextField, '搜索 Compose 项目'), findsOneWidget);

    // When already on the list, bare Escape is not swallowed.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(parentSawEscapeDown, 2);
  });
}

class _ManagedComposeService extends ComposeService {
  _ManagedComposeService(FakeContainerBridge bridge)
    : super(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
      );

  int upCalls = 0;
  final stoppedServices = <String>[];
  final execCommands = <List<String>>[];
  final cancelledTasks = <String>[];
  final downCalls =
      <({String? file, String? projectName, bool removeOrphans})>[];
  final downProjectCalls =
      <
        ({
          List<String> files,
          String? path,
          bool removeOrphans,
          bool removeVolumes,
        })
      >[];
  final buildCalls = <({List<String> services, bool noCache})>[];
  final pullCalls = <List<String>>[];
  final restartCalls = <List<String>>[];
  List<Map<String, Object?>> listedTasks = const [];

  @override
  Future<List<ComposeBrowseProject>> listBrowseProjects() async => [
    ComposeBrowseProject(
      name: 'shop',
      identity: 'shop-id',
      managedDirectory: '/managed',
      workingDirectory: '/managed',
      configFiles: '/managed/compose.yaml',
      directoryIdentity: 'dir-1',
      source: ComposeProjectInput(
        files: ['/managed/compose.yaml'],
        projectName: 'shop',
      ),
      services: const [
        ComposeProjectService(
          serviceName: 'web',
          containerId: 'cid-web',
          state: ContainerState.running,
        ),
        ComposeProjectService(
          serviceName: 'db',
          containerId: 'cid-db',
          state: ContainerState.stopped,
        ),
      ],
    ),
  ];

  @override
  Future<ComposeRunResult> upProject(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool noDeps = false,
    bool wait = false,
    bool build = false,
    bool noBuild = false,
    bool dryRun = false,
    bool forceRecreate = false,
    String? pull,
    bool protectRollout = false,
  }) async {
    upCalls++;
    return const ComposeRunResult(
      exitCode: 0,
      output: 'up ok',
      truncated: false,
    );
  }

  @override
  Future<ComposeRunResult> down({
    String? file,
    String? projectName,
    bool removeOrphans = false,
  }) async {
    downCalls.add((
      file: file,
      projectName: projectName,
      removeOrphans: removeOrphans,
    ));
    return const ComposeRunResult(
      exitCode: 0,
      output: 'down ok',
      truncated: false,
    );
  }

  @override
  Future<ComposeRunResult> downProject(
    ComposeProjectInput input, {
    String? path,
    bool removeOrphans = false,
    bool removeVolumes = false,
    String? removeImages,
    int? timeoutSeconds,
  }) async {
    downProjectCalls.add((
      files: input.files,
      path: path,
      removeOrphans: removeOrphans,
      removeVolumes: removeVolumes,
    ));
    return const ComposeRunResult(
      exitCode: 0,
      output: 'down project ok',
      truncated: false,
    );
  }

  @override
  Future<ComposeRunResult> buildServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool noCache = false,
    bool pull = false,
    Map<String, String> buildArgs = const {},
    Duration? timeout,
  }) async {
    buildCalls.add((services: services, noCache: noCache));
    return const ComposeRunResult(
      exitCode: 0,
      output: 'build ok',
      truncated: false,
    );
  }

  @override
  Future<ComposeRunResult> pullServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool ignorePullFailures = false,
    String? policy,
    Duration? timeout,
  }) async {
    pullCalls.add(services);
    return const ComposeRunResult(
      exitCode: 0,
      output: 'pull ok',
      truncated: false,
    );
  }

  @override
  Future<ComposeRunResult> restartServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    int? timeoutSeconds,
    bool noDeps = false,
  }) async {
    restartCalls.add(services);
    return const ComposeRunResult(
      exitCode: 0,
      output: 'restart ok',
      truncated: false,
    );
  }

  @override
  List<Map<String, Object?>> listTasks({
    String? project,
    bool includeCompleted = true,
  }) => listedTasks
      .where((row) {
        if (!includeCompleted && row['completed'] == true) return false;
        if (project != null && row['project'] != project) return false;
        return true;
      })
      .toList(growable: false);

  @override
  Future<ComposeRunResult> stopService(
    ComposeProjectInput input, {
    required String path,
    required String service,
  }) async {
    stoppedServices.add(service);
    return const ComposeRunResult(
      exitCode: 0,
      output: 'stopped',
      truncated: false,
    );
  }

  @override
  Future<ContainerExecResult> execService(
    ComposeProjectInput input, {
    required String path,
    required String service,
    required List<String> command,
    int? index,
  }) async {
    execCommands.add(command);
    return const ContainerExecResult(
      exitCode: 0,
      stdout: 'exec-ok',
      stderr: '',
      stdoutTruncated: false,
      stderrTruncated: false,
    );
  }

  @override
  Future<({String stdout, String stderr, bool truncated})> readServiceLogs(
    ComposeProjectInput input, {
    required String path,
    required String service,
    required int tail,
    int? index,
    String? since,
  }) async => (stdout: '$service log line\n', stderr: '', truncated: false);

  @override
  Future<Map<String, Object?>> effectiveConfig(
    ComposeProjectInput input,
  ) async => {
    'name': 'shop',
    'services': {
      'web': {'image': 'nginx:1'},
    },
  };

  @override
  Future<Map<String, Object?>> validateConfig(
    String file, {
    bool summary = false,
  }) async => {
    'valid': true,
    'services': [
      {
        'service': 'web',
        'readOnlyRoot': true,
        'networkDisabled': false,
        'neverPull': false,
        'readOnlyBindCount': 1,
        'writableBindCount': 0,
      },
    ],
  };

  @override
  Future<List<ComposeEvent>> readEvents({
    String? path,
    String? projectName,
    String? service,
    String? containerId,
    String? since,
  }) async => [
    ComposeEvent.fromDocker({
      'Type': 'container',
      'Action': 'start',
      'Actor': {
        'ID': 'a' * 64,
        'Attributes': {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.service': 'web',
        },
      },
      'time': 1766000000,
      'timeNano': 1766000000000000000,
    })!,
  ];

  @override
  Map<String, Object?> submitTask(
    ComposeProjectInput input, {
    required String path,
    required String service,
    List<String> command = const [],
    String? entrypoint,
    String? stdin,
    List<String> volumes = const [],
    bool noDeps = false,
    bool rm = true,
  }) => {'taskId': 'gcm-task-1', 'state': 'starting'};

  @override
  Future<Map<String, Object?>> taskStatus(String taskId) async => {
    'taskId': taskId,
    'state': 'running',
    'containerId': 'b' * 64,
  };

  @override
  Future<Map<String, Object?>> cancelTask(String taskId) async {
    cancelledTasks.add(taskId);
    return {
      'taskId': taskId,
      'state': 'exited',
      'exitCode': 143,
      'stopStatus': 'stopConfirmed',
    };
  }
}

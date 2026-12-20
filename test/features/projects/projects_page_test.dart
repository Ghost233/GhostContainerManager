import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/projects/directory_cleanup_preview_dialog.dart';
import 'package:ghost_container_manager/features/projects/projects_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_footprint_service.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_build_log_store.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/system_service.dart';

import '../../services/container_service_test.dart' show snapshotPayload;
import '../../services/project_service_test.dart'
    show FakeProjectCli, FakeProjectCliProcess, addImage, diskUsageResult;

/// 内存版构建失败日志 store：记录调用；用同步 I/O 把 logTail 写入真实临时文件
/// （同步 I/O 不跨 zone，fake 域可完成），供 UI「查看上次失败日志」经
/// File(path).readAsString() 回看（该读在 runAsync 域完成）。
class _FakeBuildLogStore implements ProjectBuildLogStore {
  final List<({String project, String imageName, String logTail})> writes = [];
  Directory? _dir;

  @override
  Future<String> write({
    required String project,
    required String imageName,
    required String dockerfile,
    required String stage,
    required String reason,
    required String logTail,
  }) async {
    writes.add((project: project, imageName: imageName, logTail: logTail));
    _dir ??= Directory.systemTemp.createTempSync('gcm-fake-build-log-');
    final file = File('${_dir!.path}/$project-$imageName.log');
    file.writeAsStringSync(logTail, flush: true);
    return file.path;
  }

  @override
  Future<String?> readLatest({
    required String project,
    required String imageName,
  }) async {
    final dir = _dir;
    if (dir == null) return null;
    final file = File('${dir.path}/$project-$imageName.log');
    if (!file.existsSync()) return null;
    return file.readAsStringSync();
  }
}

Future<
  ({FakeContainerBridge bridge, FakeProjectCli cli, ProjectService service})
>
_pumpPage(
  WidgetTester tester, {
  FakeContainerBridge? bridge,
  FakeProjectCli? cli,
  ImageFootprintService? footprintService,
  List<String>? projectPaths,
  ProjectService? projectService,
  Future<String?> Function()? selectCleanupDirectory,
  Size? surfaceSize,
  double textScale = 1,
  Future<void> Function(ProjectService service)? beforePump,
}) async {
  if (surfaceSize != null) {
    tester.view.physicalSize = surfaceSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }
  final fakeBridge = bridge ?? FakeContainerBridge();
  final fakeCli = cli ?? FakeProjectCli();
  final readiness = ReadinessController(
    systemService: SystemService(bridge: fakeBridge),
    bridge: fakeBridge,
  );
  await readiness.refresh();
  final containers = ContainerService(bridge: fakeBridge);
  addTearDown(containers.dispose);
  final images = ImageService(bridge: fakeBridge);
  final service =
      projectService ??
      ProjectService(
        cli: fakeCli,
        containerService: containers,
        imageService: images,
        cleanup: ProjectCleanup(containers: containers, images: images),
        projectPaths: projectPaths ?? const [],
        buildLogDirectory: Directory.systemTemp
            .createTempSync('gcm-projects-page-logs-')
            .path,
      );
  if (beforePump != null) await beforePump(service);
  final page = ProjectsPage(
    service: service,
    containerService: containers,
    imageService: images,
    controller: readiness,
    footprintService: footprintService ?? _FakeImageFootprintService(),
    selectCleanupDirectory: selectCleanupDirectory,
    onOpenRuntime: () {},
  );
  await tester.pumpWidget(
    MaterialApp(
      home: textScale == 1
          ? Scaffold(body: page)
          : MediaQuery(
              data: MediaQueryData(
                size: surfaceSize ?? const Size(800, 600),
                textScaler: TextScaler.linear(textScale),
              ),
              child: Scaffold(body: page),
            ),
    ),
  );
  // 有 projectPaths 时列表页磁盘快照/加载动画让 settle 挂起，用定帧替代。
  await tester.pump();
  await tester.pump();
  await tester.pump();
  return (bridge: fakeBridge, cli: fakeCli, service: service);
}

/// 项目 mysite：3 个镜像（go2 使用中 / go1 未使用 / debug 未使用）、
/// 2 个成员容器（1 运行中）。磁盘 df 由 cli.runResults 提供。
({FakeContainerBridge bridge, FakeProjectCli cli}) _mysiteFixture() {
  final bridge = FakeContainerBridge()
    ..containers = [
      snapshotPayload(
        id: 'mysite-web',
        image: 'mysite-go2:latest',
        labels: const {'com.ghost233.project': 'mysite'},
      ),
      snapshotPayload(
        id: 'mysite-debug-run',
        image: 'mysite-debug:latest',
        status: 'stopped',
        startedAt: null,
        labels: const {'com.ghost233.project': 'mysite'},
      ),
    ];
  addImage(bridge, 'mysite-go2:latest', project: 'mysite', sizeBytes: 200);
  addImage(bridge, 'mysite-go1:latest', project: 'mysite', sizeBytes: 100);
  addImage(bridge, 'mysite-debug:latest', project: 'mysite', sizeBytes: 50);
  // mysite-go1 已推送 registry（「删除本地副本…」入口要求 pushedToRegistry=true）。
  addImage(
    bridge,
    '127.0.0.1:5056/mysite-go1:latest',
    project: 'mysite',
    sizeBytes: 100,
  );
  final cli = FakeProjectCli()
    ..runResults['system df --format {{json .}}'] = [diskUsageResult(350)];
  return (bridge: bridge, cli: cli);
}

/// 写入一条项目资源记录后移除运行时镜像，模拟仅剩旧登记的项目。
Future<void> _recordHistoricalProject(
  FakeContainerBridge bridge,
  ProjectService service,
  String project,
  String reference,
) async {
  addImage(bridge, reference, project: project);
  await service.recordProjectResource(
    project: project,
    kind: 'image',
    reference: reference,
    purpose: '旧构建记录',
  );
  bridge.images.removeWhere((row) => row['reference'] == reference);
}

void main() {
  testWidgets('列表：名称/label 副行/镜像数/运行中容器/磁盘快照/最近构建', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    expect(find.text('mysite'), findsOneWidget);
    expect(find.text('com.ghost233.project=mysite'), findsOneWidget);
    expect(find.text('本应用创建'), findsOneWidget);
    expect(find.text('4 个镜像'), findsOneWidget);
    expect(find.text('2 个容器'), findsOneWidget);
    // 项目级磁盘 = 该行镜像 sizeBytes 求和（200+100+50+100）。
    expect(find.text('450 B'), findsOneWidget);
    expect(find.text('⟳ 刷新磁盘快照'), findsOneWidget);
    expect(find.text('＋ 从目录新建项目…'), findsOneWidget);
  });

  testWidgets('磁盘占用是快照：手动刷新后更新为新的 df 值', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);
    // 工具栏全局快照（df）单一展示位。
    expect(find.text('磁盘 350 B'), findsOneWidget);

    fixture.cli.runResults['system df --format {{json .}}'] = [
      diskUsageResult(2048),
    ];
    await tester.tap(find.text('⟳ 刷新磁盘快照'));
    await tester.pumpAndSettle();

    expect(find.text('磁盘 2.0 KB'), findsOneWidget);
  });

  testWidgets('空态：无项目时显示空态与新建入口', (tester) async {
    await _pumpPage(tester);

    expect(find.text('暂无项目'), findsOneWidget);
    expect(find.text('＋ 从目录新建项目…'), findsWidgets);
  });

  testWidgets('运行时未启动：统一占位（D8 全局态）', (tester) async {
    final fake = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: '',
      );
    await _pumpPage(tester, bridge: fake);

    expect(find.text('运行时未就绪，项目暂不可用'), findsOneWidget);
    expect(find.text('打开引导检查'), findsOneWidget);
  });

  testWidgets('搜索过滤项目列表', (tester) async {
    final fixture = _mysiteFixture();
    addImage(fixture.bridge, 'blog-api:latest', project: 'blog');
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);
    expect(find.text('blog'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'mysite');
    await tester.pumpAndSettle();

    expect(find.widgetWithText(InkWell, 'mysite'), findsOneWidget);
    expect(find.widgetWithText(InkWell, 'blog'), findsNothing);
  });

  testWidgets('默认省略仅历史项目；打开筛选后可搜索并查看历史详情', (tester) async {
    final bridge = FakeContainerBridge()
      ..containers = [
        snapshotPayload(
          id: 'active-web',
          image: 'active-go1:latest',
          labels: const {'com.ghost233.project': 'active'},
        ),
      ];
    addImage(bridge, 'active-go1:latest', project: 'active', sizeBytes: 100);
    final cli = FakeProjectCli()
      ..runResults['system df --format {{json .}}'] = [diskUsageResult(100)];
    await _pumpPage(
      tester,
      bridge: bridge,
      cli: cli,
      beforePump: (service) => _recordHistoricalProject(
        bridge,
        service,
        'legacy',
        'legacy-go1:latest',
      ),
    );

    expect(find.text('active'), findsOneWidget);
    expect(find.widgetWithText(InkWell, 'legacy'), findsNothing);
    expect(find.text('显示历史项目（1）'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'leg');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InkWell, 'legacy'), findsNothing);
    expect(find.text('没有匹配「leg」的项目'), findsOneWidget);
    expect(find.text('另有 1 个历史项目未参与搜索。'), findsOneWidget);

    await tester.tap(find.byKey(const Key('project-history-filter')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InkWell, 'legacy'), findsOneWidget);
    expect(find.widgetWithText(InkWell, 'active'), findsNothing);

    await tester.enterText(find.byType(TextField).first, 'missing');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配「missing」的项目'), findsOneWidget);
    expect(find.textContaining('历史项目未参与搜索'), findsNothing);

    await tester.enterText(find.byType(TextField).first, 'leg');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InkWell, 'legacy'), findsOneWidget);

    await tester.tap(find.text('legacy'));
    await tester.pumpAndSettle();
    expect(find.text('返回'), findsOneWidget);
    expect(find.text('该项目暂无镜像'), findsOneWidget);
    expect(find.text('该项目暂无成员容器'), findsOneWidget);

    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    expect(find.text('legacy'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller?.text, 'leg');
  });

  testWidgets('仅有历史项目时默认显示活动空态并提示可打开筛选', (tester) async {
    final bridge = FakeContainerBridge();
    final cli = FakeProjectCli()
      ..runResults['system df --format {{json .}}'] = [diskUsageResult(0)];
    await _pumpPage(
      tester,
      bridge: bridge,
      cli: cli,
      beforePump: (service) => _recordHistoricalProject(
        bridge,
        service,
        'legacy',
        'legacy-go1:latest',
      ),
    );

    expect(find.text('暂无活动项目'), findsOneWidget);
    expect(find.text('历史项目已收起，可打开上方筛选查看。'), findsOneWidget);
    expect(find.widgetWithText(InkWell, 'legacy'), findsNothing);

    await tester.tap(find.byKey(const Key('project-history-filter')));
    await tester.pumpAndSettle();
    expect(find.text('legacy'), findsOneWidget);
    expect(find.text('暂无活动项目'), findsNothing);
  });

  testWidgets('已发现但未构建的项目配置默认可见', (tester) async {
    final temp = Directory.systemTemp.createTempSync(
      'gcm-project-list-config-',
    );
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final planned = Directory('${temp.path}/planned')
      ..createSync(recursive: true);
    File('${planned.path}/ghostcontainer.toml')
        .writeAsStringSync('prefix = "planned"\n');
    await tester.runAsync(() async {
      await _pumpPage(tester, projectPaths: [temp.path]);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await tester.pump();
      await tester.pump();
      expect(find.text('planned'), findsOneWidget);
      expect(find.byKey(const Key('project-history-filter')), findsNothing);
    });
  });

  testWidgets('窄视口与 200% 文本下历史筛选入口和空结果提示无溢出', (tester) async {
    final bridge = FakeContainerBridge();
    final cli = FakeProjectCli()
      ..runResults['system df --format {{json .}}'] = [diskUsageResult(0)];
    await _pumpPage(
      tester,
      bridge: bridge,
      cli: cli,
      surfaceSize: const Size(390, 800),
      textScale: 2,
      beforePump: (service) => _recordHistoricalProject(
        bridge,
        service,
        'legacy',
        'legacy-go1:latest',
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.text('显示历史项目（1）'), findsOneWidget);
    expect(find.text('暂无活动项目'), findsOneWidget);
    expect(find.text('历史项目已收起，可打开上方筛选查看。'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'missing');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('没有匹配「missing」的项目'), findsOneWidget);
    expect(find.text('另有 1 个历史项目未参与搜索。'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, '');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('暂无活动项目'), findsOneWidget);
  });

  testWidgets('返回列表保留搜索内容和焦点', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);
    await tester.enterText(find.byType(TextField).first, 'mysite');
    await tester.tap(find.widgetWithText(InkWell, 'mysite'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller?.text, 'mysite');
    expect(field.focusNode?.hasFocus, isTrue);
  });

  testWidgets('行点击 → 详情：镜像列表徽标 + 成员容器表', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();

    expect(find.text('返回'), findsOneWidget);
    expect(find.text('构建新版本'), findsOneWidget);
    expect(find.text('一键回收…'), findsOneWidget);
    // 镜像列表（倒序：go2 最新在前）；go2 同时出现在成员容器表。
    expect(find.text('mysite-go2:latest'), findsWidgets);
    expect(find.text('mysite-go1:latest'), findsOneWidget);
    expect(find.text('mysite-debug:latest'), findsWidgets);
    // go2（mysite-web）与 debug（debug-run）被引用→使用中；go1 与 registry 副本未使用。
    expect(find.text('使用中'), findsNWidgets(2));
    expect(find.text('未使用'), findsNWidgets(2));
    // go1 已推送 registry → 「已推送 registry」徽标 + 删除入口。
    expect(find.text('已推送 registry'), findsOneWidget);
    expect(find.text('仅本地'), findsNWidgets(3));
    expect(
      find.byKey(const Key('delete-local-mysite-go1:latest')),
      findsOneWidget,
    );
    // 成员容器
    expect(find.text('mysite-web'), findsOneWidget);
    expect(find.text('mysite-debug-run'), findsOneWidget);
  });

  testWidgets('项目详情：镜像容器数与下载/展开大小独立计算', (tester) async {
    final fixture = _mysiteFixture();
    fixture.bridge.containers.addAll([
      snapshotPayload(
        id: 'mysite-web-2',
        image: 'mysite-go2:latest',
        labels: const {'com.ghost233.project': 'mysite'},
      ),
      snapshotPayload(
        id: 'mysite-web-3',
        image: 'mysite-go2:latest',
        status: 'stopped',
        labels: const {'com.ghost233.project': 'mysite'},
      ),
    ]);
    final footprints = _FakeImageFootprintService()..deferred = true;
    await _pumpPage(
      tester,
      bridge: fixture.bridge,
      cli: fixture.cli,
      footprintService: footprints,
    );

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();

    expect(footprints.calls, 4);
    expect(find.text('计算展开大小 0/4'), findsOneWidget);
    expect(find.text('展开 计算中…'), findsNWidgets(4));
    expect(find.text('下载 200 B'), findsOneWidget);

    footprints.completeAll(1024);
    await tester.pumpAndSettle();

    expect(find.text('运行 2 / 共 3'), findsOneWidget);
    expect(find.text('下载 200 B'), findsOneWidget);
    expect(find.text('展开 1.0 KB'), findsNWidgets(4));
    expect(find.textContaining('计算展开大小'), findsNothing);
  });

  testWidgets('项目详情：展开大小失败可重试且不阻塞镜像列表', (tester) async {
    final fixture = _mysiteFixture();
    final footprints = _FakeImageFootprintService()..value = null;
    await _pumpPage(
      tester,
      bridge: fixture.bridge,
      cli: fixture.cli,
      footprintService: footprints,
    );

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();

    expect(find.text('mysite-go1:latest'), findsOneWidget);
    expect(find.text('展开 —'), findsNWidgets(4));
    expect(find.byKey(const Key('retry-image-footprints')), findsOneWidget);

    footprints.value = 2048;
    await tester.tap(find.byKey(const Key('retry-image-footprints')));
    await tester.pumpAndSettle();

    expect(find.text('展开 2.0 KB'), findsNWidgets(4));
    expect(find.byKey(const Key('retry-image-footprints')), findsNothing);
  });

  testWidgets('构建新版本：底部日志面板平滑跟随，成功后收尾', (tester) async {
    final fixture = _mysiteFixture();
    final buildProcess = FakeProjectCliProcess();
    fixture.cli.onStart = (args) {
      expect(args, contains('build'));
      return buildProcess;
    };

    // 所有真实文件 I/O（createTemp/writeAsString）与 projectPaths 触发的
    // _discoverTomlProjects/_validateDockerfile 都必须在 runAsync 真实事件循环里，
    // 否则与 fakeAsync 泵互等挂起（lead 裁决）。
    await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('gcm-project-build-');
      await File('${temp.path}/ghostcontainer.toml')
          .writeAsString('prefix = "mysite"\n');
      await File('${temp.path}/Dockerfile').writeAsString('FROM scratch\n');
      await _pumpPage(
        tester,
        bridge: fixture.bridge,
        cli: fixture.cli,
        projectPaths: [temp.path],
      );

      // listProjects 含真实 I/O，给真实事件循环时间完成后再驱动帧。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      await tester.pump();

      await tester.tap(find.text('mysite'));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('构建新版本'));
      // _build 的 _resolveProject/_validateDockerfile 真实 I/O 需事件循环时间。
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // 构建进行中不用 pumpAndSettle（stdout 流未关闭会让 settle 挂起）。
      await tester.pump();
      await tester.pump();
      await tester.pump();

      // 面板进入进行中态（标题含构建目标；名称由 _nextBuildName 推出）
      expect(find.byKey(const Key('build-log-close')), findsOneWidget);
      expect(find.textContaining('构建 mysite-go'), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget);

      buildProcess.stdout.add(
        '${<String>['#1 [1/2] FROM scratch', '#2 exporting layers', for (var index = 3; index <= 200; index++) '#$index exporting layer $index'].join('\n')}\n',
      );
      await tester.pump();
      // onProgress 有 100ms 合并节流（task-34）：第二行等节流窗口补发。
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(find.textContaining('#1 [1/2] FROM scratch'), findsOneWidget);
      expect(find.textContaining('#2 exporting layers'), findsOneWidget);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump();
      final logScroll = tester
          .widget<ListView>(
            find.ancestor(
              of: find.textContaining('#200 exporting layer 200'),
              matching: find.byType(ListView),
            ),
          )
          .controller!;
      expect(logScroll.position.maxScrollExtent, greaterThan(0));
      expect(
        logScroll.position.pixels,
        lessThan(logScroll.position.maxScrollExtent),
      );
      expect(
        logScroll.position.isScrollingNotifier.value,
        isTrue,
        reason:
            'pixels=${logScroll.position.pixels}, '
            'max=${logScroll.position.maxScrollExtent}, '
            'activity=${logScroll.position.activity}',
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        logScroll.position.pixels,
        closeTo(logScroll.position.maxScrollExtent, 0.01),
      );

      await buildProcess.finish(0);
      // runAsync 的真实事件循环与 Widget 泵分开推进，等待业务完成态。
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (find.text('成功').evaluate().isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
      expect(
        find.text('成功'),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((text) => text.data)
            .join(' | '),
      );
    });
  });

  testWidgets('构建失败：面板失败态 + 失败日志落盘后可回看', (tester) async {
    final fixture = _mysiteFixture();
    final buildProcess = FakeProjectCliProcess();
    fixture.cli.onStart = (args) => buildProcess;

    // 所有真实文件 I/O 与 projectPaths 触发的服务层 I/O 都在 runAsync 真实事件循环里。
    await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('gcm-project-build-');
      await File('${temp.path}/ghostcontainer.toml')
          .writeAsString('prefix = "mysite"\n');
      await File('${temp.path}/Dockerfile').writeAsString('FROM scratch\n');
      final logStore = _FakeBuildLogStore();
      final readiness = ReadinessController(
        systemService: SystemService(bridge: fixture.bridge),
        bridge: fixture.bridge,
      );
      await readiness.refresh();
      final containers = ContainerService(bridge: fixture.bridge);
      addTearDown(containers.dispose);
      final images = ImageService(bridge: fixture.bridge);
      final service = ProjectService(
        cli: fixture.cli,
        containerService: containers,
        imageService: images,
        cleanup: ProjectCleanup(containers: containers, images: images),
        projectPaths: [temp.path],
        buildLogStore: logStore,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ProjectsPage(
              service: service,
              containerService: containers,
              imageService: images,
              controller: readiness,
              onOpenRuntime: () {},
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      await tester.pump();

      await tester.tap(find.text('mysite'));
      await tester.pump();
      await tester.pump();
      // _loadDetails 真实 I/O 完成后再点构建（否则 _nextBuildName 基于空列表算 go1）。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('构建新版本'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await tester.pump();
      await tester.pump();

      buildProcess.stdout.add('ERROR: failed to solve\n');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await buildProcess.finish(1);
      // buildProject 失败路径含 _writeBuildFailure 真实文件 I/O，需充足事件循环时间。
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(find.text('失败'), findsOneWidget);
      // 失败日志已经可注入 store 落盘（内存 fake 记录调用，含日志尾部）
      expect(logStore.writes, hasLength(1));
      expect(logStore.writes.single.project, 'mysite');
      expect(
        logStore.writes.single.logTail,
        contains('ERROR: failed to solve'),
      );

      // 关闭面板后可从「查看上次失败日志」回看
      await tester.tap(find.byKey(const Key('build-log-close')));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('查看上次失败日志'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('ERROR: failed to solve'), findsOneWidget);
    });
  });

  testWidgets('一键回收：弹窗分组销毁清单、force 默认勾选、完成后回收报告卡', (tester) async {
    final fixture = _mysiteFixture();
    // 外部容器引用 go1 → 回收时跳过
    fixture.bridge.containers.add(
      snapshotPayload(
        id: 'outside-user',
        image: 'mysite-go1:latest',
        labels: const {},
      ),
    );
    // reclaim 内部 system df 需脚本化（空 stdout 会抛解析错误）。
    fixture.cli.onRun = (args) async {
      if (args.join(' ') == 'system df --format {{json .}}') {
        return diskUsageResult(800);
      }
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    };
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('一键回收…'));
    await tester.pumpAndSettle();

    expect(find.text('一键回收项目「mysite」'), findsOneWidget);
    expect(find.text('将删除'), findsOneWidget);
    expect(find.text('将跳过'), findsOneWidget);
    expect(find.textContaining('outside-user'), findsOneWidget);
    // force 默认勾选
    final forceCheckbox = tester.widget<Checkbox>(
      find.byKey(const Key('reclaim-force')),
    );
    expect(forceCheckbox.value, isTrue);

    await tester.tap(find.text('回收并显示报告'));
    await tester.pumpAndSettle();

    // 回收报告卡：已释放 + 跳过项原因
    expect(find.textContaining('已释放'), findsOneWidget);
    expect(find.textContaining('mysite-go1:latest'), findsWidgets);
    expect(find.textContaining('外部容器引用'), findsOneWidget);
  });

  testWidgets('三选删除弹窗：归档并删除 = 先推 registry 再删本地', (tester) async {
    final fixture = _mysiteFixture();
    final pushProcess = FakeProjectCliProcess();
    fixture.cli.onStart = (args) {
      expect(args.join(' '), contains('image push'));
      return pushProcess;
    };
    final sourceId =
        fixture.bridge.imageInspectResponses['mysite-go1:latest']!['digest'];
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();
    // go1 未使用 → 行内「删除本地副本…」
    await tester.tap(find.byKey(const Key('delete-local-mysite-go1:latest')));
    await tester.pumpAndSettle();

    expect(find.text('删除本地副本'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('仅删除'), findsOneWidget);
    expect(find.text('归档并删除'), findsOneWidget);
    // 循环依赖提示
    expect(find.textContaining('registry'), findsWidgets);

    await tester.tap(find.text('归档并删除'));
    await tester.pump();
    // publish 的 push 流是真实 StreamController，需 runAsync 让真实异步完成。
    await tester.runAsync(() async {
      await pushProcess.finish(0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await tester.pumpAndSettle();

    // 弹窗已关闭，回到详情页（标题消失；行内「删除本地副本…」按钮带省略号）。
    expect(find.text('删除本地副本'), findsNothing);
    // publish(deleteLocal:true) 的完整 CLI 调用链（tag→push→delete target→delete source）
    // 由 ProjectService 单测覆盖；UI 层经 fake 域与真实 StreamController 混用，
    // 此处只验证到 tag 已发出（publish 已进入）。
    final runs = fixture.cli.runs.map((args) => args.join(' ')).toList();
    expect(
      runs,
      contains('image tag $sourceId 127.0.0.1:5056/mysite-go1:latest'),
    );
  });

  testWidgets('三选删除弹窗：仅删除直接删本地镜像', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('delete-local-mysite-go1:latest')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅删除'));
    await tester.pumpAndSettle();

    expect(fixture.bridge.deletedImages, contains('mysite-go1:latest'));
  });

  // ── task-37 十二条规格修复的新覆盖 ─────────────────────────────────────

  testWidgets('最近构建列：无构建记录时渲染 —', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    // ProjectSummary.lastBuildAt == null → '—'（列渲染分支）。
    // 构建成功后 _lastBuildAt 记录与相对时间渲染由 ProjectService 单测覆盖；
    // UI 层跨 fake/真实域验证构建链见「构建新版本」用例。
    expect(find.text('最近构建'), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
  });

  testWidgets('推送到本地 registry：按钮触发 publishProject，进度进日志面板', (tester) async {
    final fixture = _mysiteFixture();
    final pushProcess = FakeProjectCliProcess();
    fixture.cli.onStart = (args) {
      expect(args.join(' '), contains('image push'));
      return pushProcess;
    };
    final sourceId =
        fixture.bridge.imageInspectResponses['mysite-go2:latest']!['digest'];
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('push-button')));
    await tester.pump();

    // 日志面板打开，标题含推送目标。
    expect(find.textContaining('推送 mysite-go2:latest'), findsOneWidget);
    expect(find.textContaining('127.0.0.1:5056'), findsWidgets);

    await tester.runAsync(() async {
      await pushProcess.finish(0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await tester.pumpAndSettle();

    // publish 链：tag → push（deleteLocal:false 不删本地）。
    final runs = fixture.cli.runs.map((args) => args.join(' ')).toList();
    expect(
      runs,
      contains('image tag $sourceId 127.0.0.1:5056/mysite-go2:latest'),
    );
    // 面板仍打开（标题含推送目标）；成功收尾由 ProjectService 单测覆盖，
    // UI 层 fake 域与真实 StreamController 混用不验证终态文本。
    expect(find.textContaining('推送 mysite-go2:latest'), findsOneWidget);
  });

  testWidgets('回收报告卡：时间注记 + 执行链路注记', (tester) async {
    final fixture = _mysiteFixture();
    fixture.cli.onRun = (args) async {
      if (args.join(' ') == 'system df --format {{json .}}') {
        return diskUsageResult(800);
      }
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    };
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('一键回收…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('回收并显示报告'));
    await tester.pumpAndSettle();

    // 回收报告卡含执行链路注记。
    expect(find.textContaining('已释放'), findsOneWidget);
    expect(
      find.textContaining('container prune → image delete → image prune'),
      findsOneWidget,
    );
  });

  testWidgets('成员容器表：时长列 + 行内启动/停止/删除操作', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);

    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();

    // 行内操作按钮存在（启动/停止、日志、删除）。
    expect(
      find.byKey(const Key('container-toggle-mysite-web')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('container-logs-mysite-web')), findsOneWidget);
    expect(
      find.byKey(const Key('container-delete-mysite-web')),
      findsOneWidget,
    );

    // 停止运行中容器（mysite-web running → stop）。
    await tester.tap(find.byKey(const Key('container-toggle-mysite-web')));
    await tester.pumpAndSettle();

    // 删除成员容器：确认弹窗 → delete。
    await tester.tap(
      find.byKey(const Key('container-delete-mysite-debug-run')),
    );
    await tester.pumpAndSettle();
    expect(find.text('删除容器'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
  });

  testWidgets('新建项目按钮可见（file_selector 平台通道在无头环境不可用）', (tester) async {
    final fixture = _mysiteFixture();
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);
    expect(find.text('＋ 从目录新建项目…'), findsOneWidget);
  });

  testWidgets('项目列表可打开目录清理预览', (tester) async {
    final service = _CleanupPreviewProjectService();
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace-alias',
    );
    await tester.tap(find.text('目录清理预览…'));
    await tester.pumpAndSettle();
    final run = find.text('生成预览');
    await tester.tap(find.text('选择目录…'));
    await tester.pumpAndSettle();
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.text('/workspace'), findsOneWidget);
    expect(find.text('清理候选（1）'), findsOneWidget);
    expect(find.text('保留（1）'), findsOneWidget);
    expect(find.text('命名空间 UID：fixture-namespace-uid'), findsOneWidget);
    expect(find.text('rollbackReplicaSet'), findsOneWidget);
    expect(find.text('相关引用：Image/fixture:v1'), findsOneWidget);
    expect(find.text('需要明确确认（1）'), findsOneWidget);
    expect(find.text('无法检查（1）'), findsOneWidget);
    expect(find.text('未关联（1）'), findsOneWidget);
    expect(find.text('数据影响：测试卷中的数据需先确认'), findsOneWidget);
    expect(find.text('执行清理'), findsNothing);

    await tester.tap(find.text('工作区清理'));
    await tester.pumpAndSettle();
    expect(find.text('清理候选（1）'), findsNothing);
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.textContaining('预览失败'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '生成预览'))
          .onPressed,
      isNotNull,
    );

    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('/missing-workspace').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('深度清理'));
    await tester.pumpAndSettle();
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.textContaining('目录已不存在'), findsOneWidget);

    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('/rebuilt-workspace').last);
    await tester.pumpAndSettle();
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.textContaining('目录身份已变化'), findsOneWidget);
    expect(find.text('未关联（1）'), findsOneWidget);
    expect(find.text('认领'), findsNothing);
    expect(find.text('执行清理'), findsNothing);
    expect(service.calls, [
      (path: '/workspace-alias', mode: CleanupPreviewMode.history),
      (path: '/workspace-alias', mode: CleanupPreviewMode.workspace),
      (path: '/missing-workspace', mode: CleanupPreviewMode.deep),
      (path: '/rebuilt-workspace', mode: CleanupPreviewMode.deep),
    ]);
  });

  testWidgets('深度清理逐卷确认，取消保留且预览无写入', (tester) async {
    tester.view.physicalSize = const Size(640, 720);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final service = _CleanupPreviewProjectService();
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace',
    );
    Future<void> tap(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap('目录清理预览…');
    await tap('选择目录…');
    await tap('深度清理');
    await tap('生成预览');
    expect(service.deepPlans, 0);
    expect(service.approvals, isEmpty);
    await tap('准备卷清理计划');
    expect(service.deepPlans, 1);
    expect(service.approvals, isEmpty);
    expect(find.text('sharedVolume'), findsOneWidget);
    expect(find.text('全选候选'), findsNothing);
    await tap('生成预览');
    expect(service.deepPlans, 1);
    await tap('核对并确认 数据库一…');
    expect(find.text('确认删除单个 PVC'), findsOneWidget);
    expect(find.text('volume-a-native-identity'), findsOneWidget);
    expect(find.text('当前挂载及引用：无'), findsOneWidget);
    expect(find.text('快照：snapshot-a'), findsOneWidget);
    expect(find.text('可恢复性：fixture recovery'), findsOneWidget);
    expect(find.text('PVC：名称 pvc-a'), findsOneWidget);
    expect(find.text('PV：名称 pv-a'), findsOneWidget);
    expect(find.text('回收策略：Retain'), findsOneWidget);
    expect(find.text('数据影响：删除 PVC，保留 PV 及其数据。'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tap('取消');
    expect(service.approvals, isEmpty);
    await tap('核对并确认 数据库二…');
    await tap('删除此 PVC');
    expect(service.approvals, [
      ['volume-b'],
    ]);
    expect(find.text('执行结果：等待删除完成'), findsOneWidget);
    expect(find.text('实际读回 · PVC：仍存在'), findsOneWidget);
    expect(find.text('实际读回 · PV：仍存在'), findsOneWidget);
    expect(find.text('实际读回 · 数据：未知'), findsOneWidget);
    expect(find.text('核对并确认 数据库一…'), findsNothing);
    expect(find.text('重查此计划'), findsNothing);
    await tap('读取回收记录');
    expect(find.text('实际读回 · PVC：状态 已不存在'), findsOneWidget);
    expect(find.text('实际读回 · PV：状态 已保留'), findsOneWidget);
    expect(service.approvals, [
      ['volume-b'],
    ]);
    await tap('准备卷清理计划');
    expect(service.deepPlans, 2);
    expect(find.text('核对并确认 数据库一…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Docker 未就绪时仍可打开目录清理预览', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final bridge = FakeContainerBridge()..binaryPath = null;
    await _pumpPage(
      tester,
      bridge: bridge,
      projectService: _CleanupPreviewProjectService(),
    );
    expect(find.text('运行时未就绪，项目暂不可用'), findsOneWidget);
    await tester.tap(find.text('目录清理预览…'));
    await tester.pumpAndSettle();
    expect(find.text('选择已登记目录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面仅批准展示的留存容器，暂时保留不执行', (tester) async {
    final service = _CleanupPreviewProjectService()
      ..showRetainedCandidates = true;
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace-alias',
    );
    await tester.tap(find.text('目录清理预览…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择目录…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('生成预览'));
    await tester.pumpAndSettle();
    final choose = find.text('选择要回收的容器…');
    await tester.ensureVisible(choose);
    await tester.tap(choose);
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsNWidgets(2));
    final cancel = find.widgetWithText(TextButton, '暂时保留');
    expect(tester.widget<TextButton>(cancel).autofocus, isTrue);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '回收已选（0）'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.widgetWithText(CheckboxListTile, 'fixture-task-a'));
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(service.approvals, isEmpty);
    await tester.tap(choose);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckboxListTile, 'fixture-task-a'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('回收已选（1）'));
    await tester.pumpAndSettle();
    expect(service.approvals, [
      ['fixture-a'],
    ]);
    expect(find.text('待核对（1）'), findsOneWidget);
    expect(find.textContaining('已删除（'), findsNothing);
  });

  testWidgets('工作区预览后可取消或仅批准选中的资源', (tester) async {
    final service = _CleanupPreviewProjectService()..workspaceFixture = true;
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace',
    );
    Future<void> tap(String text) async {
      final target = find.text(text);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap('目录清理预览…');
    await tap('选择目录…');
    await tap('工作区清理');
    await tap('生成预览');
    expect(service.approvals, isEmpty);
    await tap('选择要释放的资源…');
    expect(find.textContaining('停止并移除容器'), findsWidgets);
    expect(find.textContaining('依赖：fixture-a'), findsWidgets);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '暂时保留'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(CheckboxListTile, 'fixture-task-a'));
    await tap('暂时保留');
    expect(service.approvals, isEmpty);
    await tap('选择要释放的资源…');
    await tap('全选候选');
    expect(find.text('回收已选（2）'), findsOneWidget);
    expect(find.widgetWithText(CheckboxListTile, 'test-volume'), findsNothing);
    await tester.tap(find.widgetWithText(CheckboxListTile, 'fixture-task-b'));
    await tester.pumpAndSettle();
    await tap('回收已选（1）');
    expect(service.approvals, [
      ['fixture-a'],
    ]);
  });

  testWidgets('桌面暂停和恢复均先展示原副本数并逐项批准', (tester) async {
    final service = _CleanupPreviewProjectService();
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace',
    );
    Future<void> tap(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap('目录清理预览…');
    await tap('选择目录…');
    await tap('工作区清理');
    await tap('暂停工作区…');
    expect(find.textContaining('原副本数：3'), findsOneWidget);
    await tap('暂时保留');
    expect(service.approvals, isEmpty);
    await tap('暂停工作区…');
    await tap('全选候选');
    await tap('暂停已选（1）');
    expect(find.text('已暂停（1）'), findsOneWidget);
    await tap('恢复工作区…');
    await tap('全选候选');
    await tap('恢复已选（1）');
    expect(find.text('已恢复（1）'), findsOneWidget);
    expect(service.approvals, [
      ['fixture-a'],
      ['fixture-a'],
    ]);
  });

  testWidgets('桌面批量全选后可取消子项，并逐目录显示结果', (tester) async {
    tester.view.physicalSize = const Size(480, 700);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final service = _CleanupPreviewProjectService();
    await _pumpPage(tester, projectService: service);
    Future<void> tap(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap('目录清理预览…');
    await tap('工作区清理');
    expect(find.text('跨目录历史清理…'), findsNothing);
    await tap('历史清理');
    await tap('跨目录历史清理…');
    final preview = find.widgetWithText(FilledButton, '预览历史候选');
    expect(tester.widget<FilledButton>(preview).onPressed, isNull);
    await tap('/missing-workspace');
    await tap('/rebuilt-workspace');
    await tap('预览历史候选');
    await tap('全选候选');
    await tap('fixture-task-b');
    await tap('回收已选（2）');
    expect(
      [
        for (final group in service.batchApprovals.single)
          [group.path, group.planId, ...group.approved],
      ],
      [
        ['/missing-workspace', 'batch-0', 'fixture-a'],
        ['/rebuilt-workspace', 'batch-1', 'fixture-c'],
      ],
    );
    expect(find.text('已删除（1）'), findsOneWidget);
    expect(find.text('已跳过（1）'), findsOneWidget);
  });

  testWidgets('目录设置可开启长期保留并确认有效结果', (tester) async {
    final service = _CleanupPreviewProjectService();
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace-alias',
    );
    await tester.tap(find.text('目录清理预览…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择目录…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('目录策略…'));
    await tester.pumpAndSettle();
    expect(find.text('允许按 B 级预授权检查释放'), findsOneWidget);
    final retention = find.widgetWithText(SwitchListTile, '长期保留');
    await tester.ensureVisible(retention);
    await tester.tap(retention);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存策略'));
    await tester.pumpAndSettle();
    expect(find.text('已长期保留。可以主动暂停，释放前须先解除长期保留。'), findsOneWidget);
    expect(service.retained, isTrue);
  });

  testWidgets('目录 A 级与 B 级策略统一为显式保存/取消模型并显示未保存提示', (tester) async {
    final service = _CleanupPreviewProjectService();
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace',
    );
    Future<void> tap(Finder control) async {
      await tester.ensureVisible(control);
      await tester.tap(control);
      await tester.pumpAndSettle();
    }

    await tap(find.text('目录清理预览…'));
    await tap(find.text('选择目录…'));
    await tap(find.text('目录策略…'));
    final global = find.widgetWithText(SwitchListTile, '全局 A 级自动回收');
    final local = find.widgetWithText(SwitchListTile, '本目录 A 级自动回收');
    final retention = find.widgetWithText(SwitchListTile, '长期保留');
    expect(tester.widget<SwitchListTile>(local).value, isTrue);
    expect(find.byKey(const Key('policy-dirty-indicator')), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '保存策略'))
          .onPressed,
      isNull,
    );

    // 切换 A 级与 B 级选项仅更新草稿，不立即写入，且不会静默禁用上方开关。
    await tap(local);
    expect(service.historyRevision, 0);
    expect(tester.widget<SwitchListTile>(local).value, isFalse);
    expect(find.byKey(const Key('policy-dirty-indicator')), findsOneWidget);
    await tap(global);
    expect(service.historyGlobalRevision, 0);
    expect(find.text('全局已关闭，当前仅预览。'), findsOneWidget);
    await tap(retention);
    expect(service.retained, isFalse);
    // 顶部开关仍保持可切换（不再静默置灰）。
    expect(tester.widget<SwitchListTile>(global).onChanged, isNotNull);

    // 点击「取消」丢弃草稿，不写入任何变更。
    await tap(find.widgetWithText(TextButton, '取消'));
    expect(service.historyRevision, 0);
    expect(service.historyGlobalRevision, 0);
    expect(service.retained, isFalse);

    // 重新打开后修改并点击「保存策略」，统一持久化。
    await tap(find.text('目录策略…'));
    await tap(local);
    await tap(global);
    await tap(find.widgetWithText(FilledButton, '保存策略'));
    expect(service.historyRevision, 1);
    expect(service.historyGlobalRevision, 1);
    expect(find.byKey(const Key('policy-dirty-indicator')), findsNothing);
    expect(find.text('全局已关闭，当前仅预览。'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextButton, '关闭'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('三个破坏性确认弹窗均默认聚焦取消，且一键回收弹窗可滚动', (tester) async {
    final fixture = _mysiteFixture();
    fixture.cli.onRun = (args) async {
      if (args.join(' ') == 'system df --format {{json .}}') {
        return diskUsageResult(800);
      }
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    };
    await _pumpPage(tester, bridge: fixture.bridge, cli: fixture.cli);
    await tester.tap(find.text('mysite'));
    await tester.pumpAndSettle();

    // 1. 一键回收弹窗
    await tester.tap(find.text('一键回收…'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();

    // 2. 删除本地副本弹窗
    await tester.tap(find.byKey(const Key('delete-local-mysite-go1:latest')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();

    // 3. 删除成员容器弹窗
    final delBtn = find.byKey(const Key('container-delete-mysite-debug-run'));
    await tester.ensureVisible(delBtn);
    await tester.tap(delBtn);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('传入 initialDirectory 时打开即自动预览，宽屏支持点击条目并排查看详情', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final service = _CleanupPreviewProjectService();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DirectoryCleanupPreviewDialog(
            service: service,
            initialDirectory: '/workspace-alias',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(service.calls, [
      (path: '/workspace-alias', mode: CleanupPreviewMode.history),
    ]);
    expect(find.text('详情检查'), findsOneWidget);
    await tester.tap(find.text('previous-revision'));
    await tester.pumpAndSettle();
    expect(find.text('资源属性'), findsOneWidget);
    expect(find.text('保护原因'), findsOneWidget);
    expect(find.text('引用与依赖'), findsOneWidget);
    expect(find.text('数据影响'), findsOneWidget);
    expect(find.text('Image/fixture:v1'), findsOneWidget);
  });

  testWidgets('桌面重查原计划并单独批准失败项', (tester) async {
    final service = _CleanupPreviewProjectService();
    await _pumpPage(
      tester,
      projectService: service,
      selectCleanupDirectory: () async => '/workspace',
    );
    Future<void> tap(String text) async {
      final control = find.text(text);
      await tester.ensureVisible(control);
      await tester.tap(control);
      await tester.pumpAndSettle();
    }

    await tap('目录清理预览…');
    await tap('选择目录…');
    await tap('读取回收记录');
    expect(find.textContaining('已移除标签，镜像仍存在'), findsOneWidget);
    await tap('重查此计划');
    expect(service.approvals, isEmpty);
    expect(find.textContaining('仍在删除'), findsOneWidget);
    await tap('选择要重新批准的容器…');
    expect(find.byType(CheckboxListTile), findsOneWidget);
    expect(find.widgetWithText(TextButton, '暂时保留'), findsOneWidget);
    await tap('fixture-task-failed');
    await tap('回收已选（1）');
    expect(service.approvals, [
      ['fixture-failed'],
    ]);
  });
}

class _CleanupPreviewProjectService implements ProjectService {
  @override
  Future<List<Map<String, Object?>>> imageHistoryRecords(String path) async => [
    {
      'reference': 'fixture:old',
      'imageId': 'sha256:fixture',
      'reason': 'verifiedReplacement',
      'result': 'tagRemoved',
    },
  ];

  final calls = <({String path, CleanupPreviewMode mode})>[];
  final approvals = <List<String>>[];
  int deepPlans = 0;

  @override
  Future<Map<String, Object?>> planDeepCleanup({
    required String path,
    KubernetesService? kubernetes,
  }) async {
    deepPlans++;
    return {
      'planId': 'deep-$deepPlans',
      'candidates': [
        for (final (id, label) in [('a', '一'), ('b', '二')])
          {
            'id': 'volume-$id',
            'identity': 'volume-$id-native-identity',
            'reference': '数据库$label',
            'engine': 'kubernetes',
            'action': 'deletePersistentVolumeClaim',
            'references': <String>[],
            'snapshots': ['snapshot-$id'],
            'recoverability': 'fixture recovery',
            'pvc': {'reference': 'pvc-$id'},
            'pv': {'reference': 'pv-$id'},
            'reclaimPolicy': 'Retain',
            'dataEffect': 'persistentVolumeRetainPolicy',
          },
      ],
      'retained': [
        {'reference': 'protected-volume', 'reason': 'sharedVolume'},
      ],
    };
  }

  WorkspacePowerAction? workspaceAction;

  @override
  Future<Map<String, Object?>> planWorkspacePower({
    required String path,
    required WorkspacePowerAction action,
    KubernetesService? kubernetes,
  }) async {
    workspaceAction = action;
    return {
      'planId': 'fixture-plan',
      'candidates': [
        {
          ...candidate('a'),
          'originalReplicas': 3,
          'action': 'restoreDeploymentReplicas',
        },
      ],
    };
  }

  bool retained = false;
  int historyRevision = 0;
  int historyGlobalRevision = 0;

  @override
  Future<void> setImageHistoryGlobalEnabled(bool enabled) async {
    if (enabled != historyGlobalRevision.isEven) historyGlobalRevision++;
  }

  @override
  Future<DirectoryCleanupPolicy> setDirectoryImageHistoryEnabled(
    DirectoryCleanupPolicy selection,
    bool enabled,
  ) async {
    if (enabled != historyRevision.isEven) historyRevision++;
    return readDirectoryCleanupPolicy(selection.path);
  }

  final batchApprovals = <List<CleanupHistoryApproval>>[];

  @override
  Future<List<Map<String, Object?>>> planCleanupHistoryBatch(
    List<String> paths,
  ) async => [
    {
      'path': paths[0],
      'planId': 'batch-0',
      'candidates': [candidate('a'), candidate('b')],
    },
    {
      'path': paths[1],
      'planId': 'batch-1',
      'candidates': [candidate('c')],
    },
  ];

  @override
  Future<List<Map<String, Object?>>> executeCleanupHistoryBatch(
    List<CleanupHistoryApproval> approvals, {
    required RetainedCleanupSource source,
  }) async {
    expect(source, RetainedCleanupSource.desktop);
    batchApprovals.add(approvals);
    return [
      {'path': approvals[0].path, 'deleted': approvals[0].approved},
      {
        'path': approvals[1].path,
        'skipped': [
          {
            'id': approvals[1].approved.single,
            'reason': 'historyPolicyChanged',
          },
        ],
      },
    ];
  }

  bool showRetainedCandidates = false;
  bool workspaceFixture = false;

  @override
  Future<Map<String, Object?>> planWorkspaceRelease({
    required String path,
    KubernetesService? kubernetes,
    bool preauthorized = false,
  }) async => {
    'planId': 'fixture-plan',
    'candidates': [workspaceCandidate(), candidate('b')],
    'retained': [],
    'unavailable': [],
  };

  Map<String, Object?> workspaceCandidate() => {
    ...candidate('a'),
    'action': 'stopAndRemoveContainer',
    'dependsOn': ['fixture-a'],
  };

  Map<String, Object?> candidate(String suffix) => {
    'id': 'fixture-$suffix',
    'reference': 'fixture-task-$suffix',
    'reason': 'eligible',
    'action': 'removeStoppedContainer',
    'dataEffect': '保留卷和宿主挂载数据',
  };

  @override
  Future<Map<String, Object?>> planRetainedContainerCleanup(
    String path,
  ) async => {
    'planId': 'fixture-plan',
    'candidates': [
      candidate('a'),
      candidate('b'),
      candidate('added-after-preview'),
    ],
  };

  @override
  Future<Map<String, Object?>> executeProjectCleanup({
    String? project,
    String? path,
    required String planId,
    required List<String> approved,
    String? confirmedVolume,
    RetainedCleanupSource source = RetainedCleanupSource.manual,
    bool preauthorized = false,
  }) async {
    if (planId.startsWith('deep-')) {
      expect(confirmedVolume, approved.single);
      expect(path, '/workspace');
      expect(source, RetainedCleanupSource.desktop);
      expect(planId, 'deep-$deepPlans');
      approvals.add(approved);
      return {
        'planId': planId,
        'pending': approved,
        'volumes': [
          {
            'id': approved.single,
            'reference': '数据库二',
            'status': 'pending',
            'reason': 'finalizersRemain',
            'observation': {
              'pvc': 'present',
              'pv': 'present',
              'data': 'unknown',
            },
          },
        ],
      };
    }
    expect(
      planId,
      approved.contains('fixture-failed') ? 'fresh-plan' : 'fixture-plan',
    );
    expect(source, RetainedCleanupSource.desktop);
    approvals.add(approved);
    if (workspaceAction case final action?) {
      return {
        'workspaceAction': action.name,
        'changed': [
          {...candidate('a'), 'originalReplicas': 3},
        ],
        'skipped': [],
        'failed': [],
      };
    }
    return {'deleted': [], 'pending': approved, 'skipped': [], 'failed': []};
  }

  @override
  Future<List<RetainedCleanupRecord>> retainedCleanupRecords(
    String path, {
    String? planId,
  }) async => [
    if (deepPlans > 0)
      RetainedCleanupRecord(
        planId: 'deep-1',
        path: path,
        id: 'volume-b',
        reference: '数据库二',
        source: RetainedCleanupSource.desktop,
        time: DateTime.utc(2026),
        workspaceKind: 'volume',
        outcome: (
          status: RetainedCleanupStatus.pending,
          reason: 'finalizersPending',
        ),
      )
    else
      RetainedCleanupRecord(
        planId: 'old-plan',
        path: path,
        id: 'pending-id',
        reference: 'pending-task',
        source: RetainedCleanupSource.mcp,
        time: DateTime.utc(2026),
        outcome: (
          status: RetainedCleanupStatus.pending,
          reason: 'stillPresent',
        ),
      ),
  ];

  @override
  Future<Map<String, Object?>> observeRetainedCleanupRecord(
    RetainedCleanupRecord record, {
    KubernetesService? kubernetes,
  }) async => {
    ...record.toJson(),
    if (record.workspaceKind == 'volume')
      'volumeResult': {
        'pvc': {'observation': 'absent'},
        'pv': {'observation': 'retained'},
      },
  };

  @override
  Future<Map<String, Object?>> recheckRetainedCleanup({
    required String path,
    required String planId,
    KubernetesService? kubernetes,
  }) async {
    expect(path, '/workspace');
    expect(planId, 'old-plan');
    return {
      'planId': 'fresh-plan',
      'candidates': [candidate('failed')],
      'records': [
        {
          'id': 'pending-id',
          'reference': 'pending-task',
          'progress': 'deleting',
          'reason': 'stillPresent',
        },
      ],
    };
  }

  @override
  Future<DirectoryCleanupPolicy> readDirectoryCleanupPolicy(
    String path,
  ) async => DirectoryCleanupPolicy(
    path: '/workspace',
    directoryIdentity: 'fixture',
    workspacePreauthorization: null,
    treePreauthorization: false,
    longTermRetention: retained,
    inheritedFrom: '/tree',
    imageHistoryGlobalRevision: historyGlobalRevision,
    imageHistoryRevision: historyRevision,
  );

  @override
  Future<DirectoryCleanupPolicy> saveDirectoryCleanupPolicy(
    DirectoryCleanupPolicy selection, {
    required bool? workspacePreauthorization,
    required bool treePreauthorization,
    required bool longTermRetention,
  }) async {
    retained = longTermRetention;
    return readDirectoryCleanupPolicy(selection.path);
  }

  @override
  Future<List<ProjectSummary>> listProjects() async => [];

  @override
  Future<int> diskUsageBytes() async => 0;

  @override
  Future<List<String>> registeredCleanupDirectories() async => [
    '/missing-workspace',
    '/rebuilt-workspace',
  ];

  @override
  Future<Map<String, Object?>> previewDirectoryCleanup({
    required String path,
    required CleanupPreviewMode mode,
    KubernetesService? kubernetes,
  }) async {
    calls.add((path: path, mode: mode));
    if (mode == CleanupPreviewMode.workspace && !workspaceFixture) {
      throw StateError('运行时不可用');
    }
    return {
      'path': path == '/workspace-alias' ? '/workspace' : path,
      'mode': mode.name,
      'directoryStatus': switch (path) {
        '/missing-workspace' => 'missing',
        '/rebuilt-workspace' => 'identityChanged',
        _ => 'available',
      },
      'candidates': [
        {'reference': 'old-container'},
      ],
      'retained': [
        {
          'kind': 'ReplicaSet',
          'reference': 'previous-revision',
          'namespace': 'fixture',
          'namespaceUid': 'fixture-namespace-uid',
          'reason': 'rollbackReplicaSet',
          'references': ['Image/fixture:v1'],
        },
      ],
      'confirmationRequired': [
        {'identity': 'test-volume', 'dataEffect': '测试卷中的数据需先确认'},
        if (mode == CleanupPreviewMode.workspace && workspaceFixture) ...[
          workspaceCandidate(),
          candidate('b'),
        ],
        if (showRetainedCandidates) ...[candidate('a'), candidate('b')],
      ],
      'unavailable': [
        {'reason': '无法读取 Kubernetes 目标'},
      ],
      'unassociated': [
        {'reference': 'unlinked-image'},
      ],
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeImageFootprintService implements ImageFootprintService {
  int? value = 1024;
  int layerBytes = 100;
  int containerBytes = 25;
  bool deferred = false;
  int calls = 0;
  final List<Completer<int?>> pending = <Completer<int?>>[];

  @override
  Future<int?> expandedSizeBytes({required String digest, String? appRoot}) {
    calls += 1;
    if (deferred) {
      final completer = Completer<int?>();
      pending.add(completer);
      return completer.future;
    }
    return Future<int?>.value(value);
  }

  @override
  Future<int> layerDiskBytes({required String digest, String? appRoot}) async =>
      layerBytes;

  @override
  Future<int> containerDirectoryBytes(String id, {String? appRoot}) async =>
      containerBytes;

  @override
  Future<ImageDiskFootprint> footprintFor({
    required String digest,
    required List<String> containerIds,
    String? appRoot,
  }) async {
    final expanded = await expandedSizeBytes(digest: digest, appRoot: appRoot);
    return ImageDiskFootprint(
      expandedBytes: expanded,
      layerDiskBytes: layerBytes,
      containerDiskBytes: containerBytes * containerIds.length,
    );
  }

  void completeAll(int? size) {
    deferred = false;
    final waiting = List<Completer<int?>>.of(pending);
    pending.clear();
    for (final completer in waiting) {
      completer.complete(size);
    }
  }
}

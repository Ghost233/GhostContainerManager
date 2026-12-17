import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/mounts/mounts_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/ui/components.dart';

import '../../services/mount_service_test.dart'
    show payloadWithMounts, virtiofsMount;

class _VolumeBridge extends FakeContainerBridge {
  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    final String? output = switch (arguments) {
      ['volume', 'ls', '--quiet'] =>
        volumes.isEmpty ? 'detached_cache\n' : '${volumes.keys.join('\n')}\n',
      ['volume', 'inspect', ...final names] when volumes.isNotEmpty =>
        jsonEncode([
          for (final name in names)
            volumes[name] ??
                {
                  'Name': name,
                  'Mountpoint': '/volumes/$name',
                  'Driver': 'local',
                },
        ]),
      ['volume', 'inspect', 'detached_cache'] => jsonEncode([
        {
          'Name': 'detached_cache',
          'Mountpoint': '/volumes/cache',
          'Driver': 'local',
        },
      ]),
      _ => null,
    };
    if (output == null) return super.cliRun(arguments, timeout: timeout);
    return BridgeCommandResult(exitCode: 0, stdout: output, stderr: '');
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

  setUp(() {
    fake = FakeContainerBridge();
  });

  Future<void> pump(
    WidgetTester tester, {
    bool listVolumes = false,
    ValueChanged<String>? onOpenContainer,
  }) async {
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MountsPage(
            service: MountService(
              containerService: ContainerService(bridge: fake),
              bridge: listVolumes ? fake : null,
            ),
            controller: readiness,
            onOpenRuntime: () {},
            onOpenContainer: onOpenContainer,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  test('refresh wraps non-GcmException failures', () async {
    fake.containers = [
      <String, Object?>{
        'configuration': <String, Object?>{'id': 7},
      },
    ];
    final controller = MountsController(
      service: MountService(containerService: ContainerService(bridge: fake)),
    );
    addTearDown(controller.dispose);

    await controller.refresh();

    expect(controller.loading, isFalse);
    expect(controller.mounts, isEmpty);
    expect(
      controller.lastError,
      isA<GcmException>()
          .having((e) => e.code, 'code', GcmErrorCode.internal)
          .having((e) => e.message, 'message', '未预期的错误')
          .having((e) => e.cause, 'cause', isNotNull),
    );
  });

  testWidgets('ready：聚合表列出来源与使用方，绑定挂载显示访达入口并可跳转容器', (tester) async {
    String? openedContainer;
    fake.containers = [
      payloadWithMounts('web', [
        virtiofsMount('/Users/x/site', '/usr/share', readOnly: true),
      ]),
    ];
    await pump(tester, onOpenContainer: (id) => openedContainer = id);

    expect(find.text('挂载'), findsOneWidget);
    expect(find.text('使用中'), findsOneWidget);
    expect(find.text('新建卷'), findsOneWidget);
    expect(find.text('清理未使用卷'), findsOneWidget);
    await tester.tap(find.text('/Users/x/site'));
    await tester.pumpAndSettle();
    expect(find.byType(SectionCard), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SectionCard),
        matching: find.text('/Users/x/site'),
      ),
      findsNWidgets(2),
    );
    expect(find.byType(CopyValue), findsNWidgets(3));
    expect(find.text('只读'), findsOneWidget);
    expect(find.text('web'), findsOneWidget);
    expect(find.text('/usr/share'), findsOneWidget);
    expect(find.text('ro'), findsOneWidget);
    expect(find.text('在访达中显示'), findsOneWidget);
    expect(find.text('删除卷'), findsNothing);
    await tester.tap(find.byTooltip('打开容器 web'));
    expect(openedContainer, 'web');
  });

  testWidgets('支持创建、检查、删除（取消默认聚焦）与清理命名卷', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final bridge = _VolumeBridge()
      ..volumes['detached_cache'] = {
        'Name': 'detached_cache',
        'Driver': 'local',
        'Scope': 'local',
        'Mountpoint': '/volumes/cache',
        'Labels': {'env': 'test'},
        'Options': {'type': 'tmpfs'},
      };
    fake = bridge;
    await pump(tester, listVolumes: true);

    // Create volume.
    await tester.tap(find.text('新建卷'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('create-volume-name')),
      'app_data',
    );
    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();
    expect(bridge.volumeCreateRequests.single['name'], 'app_data');

    // Inspect volume labels/options and delete with cancel autofocus.
    await tester.tap(find.text('detached_cache'));
    await tester.pumpAndSettle();
    expect(find.text('env'), findsOneWidget);
    expect(find.text('在访达中显示'), findsNothing);
    await tester.tap(find.text('删除卷'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(bridge.deletedVolumes, isEmpty);

    await tester.tap(find.text('删除卷'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '确认删除'));
    await tester.pumpAndSettle();
    expect(bridge.deletedVolumes.single.name, 'detached_cache');

    // Prune volumes with cancel autofocus.
    await tester.tap(find.text('清理未使用卷'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(FilledButton, '确认清理'));
    await tester.pumpAndSettle();
    expect(bridge.volumePruneRequests.single['all'], isFalse);
  });

  testWidgets('无容器引用的命名卷仍可查，原始视图保留容器挂载', (tester) async {
    fake = _VolumeBridge()
      ..containers = [
        payloadWithMounts('web', [
          virtiofsMount('/Users/x/site', '/usr/share'),
        ]),
      ];
    await pump(tester, listVolumes: true);
    expect(find.text('detached_cache'), findsOneWidget);
    expect(find.text('待确认'), findsOneWidget);
    await tester.tap(find.text('原始视图'));
    await tester.pumpAndSettle();
    expect(find.text('detached_cache'), findsNothing);
    expect(find.text('/Users/x/site'), findsOneWidget);
  });

  testWidgets('ready 且无挂载：空态文案', (tester) async {
    await pump(tester);

    expect(find.text('当前没有容器配置任何挂载'), findsOneWidget);
  });

  testWidgets('未就绪：全局未就绪占位，不出现表格', (tester) async {
    fake.binaryPath = null;
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MountsPage(
            service: MountService(
              containerService: ContainerService(bridge: fake),
            ),
            controller: readiness,
            onOpenRuntime: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('挂载'), findsNothing);
    expect(find.text('打开引导检查'), findsOneWidget);
  });
}

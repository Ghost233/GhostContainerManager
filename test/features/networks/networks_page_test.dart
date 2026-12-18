import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ghost_container_manager/ui/desktop_layout.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/networks/networks_page.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';
import 'package:ghost_container_manager/ui/components.dart' show CopyValue;

import '../../services/container_service_test.dart' show snapshotPayload;

const _networkListJson =
    '[{"Id":"native-bridge","Name":"bridge","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[{"Subnet":"192.168.64.0/24","Gateway":"192.168.64.1"}]}},{"Id":"native-backend","Name":"backend","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[{"Subnet":"192.168.65.0/24","Gateway":null}]}}]';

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
    fake = FakeContainerBridge()
      ..networkListResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: _networkListJson,
        stderr: '',
      )
      ..containers = [snapshotPayload(id: 'web')];
    (fake.containers.single['configuration']!
        as Map<String, Object?>)['docker'] = {
      'NetworkSettings': {
        'Networks': {
          'bridge': {'NetworkID': 'native-bridge'},
        },
      },
    };
  });

  Future<void> pump(
    WidgetTester tester, {
    DesktopLayout? layout,
    ReadResourceProtection? readProtection,
    ContainerService? containerService,
    ValueChanged<String>? onOpenContainer,
  }) async {
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NetworksPage(
            service: NetworkService(
              bridge: fake,
              containerService: ContainerService(bridge: fake),
            ),
            controller: readiness,
            layout: layout,
            readProtection: readProtection,
            containerService: containerService,
            onOpenContainer: onOpenContainer,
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
        'configuration': <String, Object?>{'id': 7},
      },
    ];
    final controller = NetworksController(
      service: NetworkService(
        bridge: fake,
        containerService: ContainerService(bridge: fake),
      ),
    );
    addTearDown(controller.dispose);

    await controller.refresh();

    expect(controller.loading, isFalse);
    expect(controller.networks, isEmpty);
    expect(
      controller.lastError,
      isA<GcmException>()
          .having((e) => e.code, 'code', GcmErrorCode.internal)
          .having((e) => e.message, 'message', '未预期的错误')
          .having((e) => e.cause, 'cause', isNotNull),
    );
  });

  testWidgets('ready：网络表含子网/模式/容器数，内建默认折叠并禁止删除', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pump(tester);
    expect(find.text('内置资源'), findsOneWidget);
    // 内置资源默认折叠，展开后可见 bridge。
    expect(find.text('bridge'), findsNothing);
    expect(find.text('新建网络'), findsOneWidget);
    expect(find.text('清理未使用网络'), findsOneWidget);
    await tester.tap(find.text('内置资源'));
    await tester.pumpAndSettle();

    expect(find.text('网络'), findsOneWidget);
    expect(find.text('bridge'), findsOneWidget);
    expect(find.text('backend'), findsOneWidget);
    expect(find.textContaining('192.168.64.0/24'), findsOneWidget);
    expect(find.textContaining('1 个容器'), findsOneWidget);

    await tester.tap(find.text('bridge'));
    await tester.pumpAndSettle();
    final deleteBtn = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, '删除网络'),
    );
    expect(deleteBtn.onPressed, isNull);
    expect(find.byTooltip('内置网络（bridge / host / none）不可删除'), findsOneWidget);
  });

  testWidgets('支持创建、连接（下拉/手动）、断开、删除与清理网络，且取消默认聚焦', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? openedContainer;
    final containerService = ContainerService(bridge: fake);
    addTearDown(containerService.dispose);
    await pump(
      tester,
      containerService: containerService,
      onOpenContainer: (id) => openedContainer = id,
    );

    // Create network.
    await tester.tap(find.text('新建网络'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('create-network-name')),
      'app-net',
    );
    await tester.enterText(
      find.byKey(const Key('create-network-subnet')),
      '172.28.0.0/16',
    );
    await tester.enterText(
      find.byKey(const Key('create-network-gateway')),
      '172.28.0.1',
    );
    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();
    expect(fake.networkCreateRequests.single['name'], 'app-net');

    // Connect container via dropdown + aliases.
    await tester.tap(find.text('backend'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, '连接容器'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('connect-container-dropdown')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('connect-container-aliases')),
      'api, v1',
    );
    await tester.tap(find.widgetWithText(FilledButton, '连接'));
    await tester.pumpAndSettle();
    expect(fake.networkConnectRequests.single, {
      'network': 'backend',
      'container': 'web',
      'aliases': ['api', 'v1'],
    });

    // Delete custom network with cancel autofocus.
    await tester.tap(find.widgetWithText(OutlinedButton, '删除网络'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.widgetWithText(FilledButton, '确认删除'));
    await tester.pumpAndSettle();
    expect(fake.deletedNetworks, ['native-backend']);

    // Open container & disconnect from bridge.
    await tester.tap(find.text('内置资源'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('bridge'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关联容器'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('打开容器 web'));
    expect(openedContainer, 'web');
    await tester.tap(find.widgetWithText(TextButton, '断开'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '确认断开'));
    await tester.pumpAndSettle();
    expect(fake.networkDisconnectRequests.single['container'], 'web');

    // Prune unused networks.
    await tester.tap(find.text('清理未使用网络'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '确认清理'));
    await tester.pumpAndSettle();
    expect(fake.networkPruneRequests, hasLength(1));
  });

  testWidgets('行展开按需加载成员容器', (tester) async {
    await pump(tester);

    await tester.tap(find.text('内置资源'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('bridge'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关联容器'));
    await tester.pumpAndSettle();

    // containerId 可复制；hostname 在 fixture 中也叫 web，不能误算重复 CopyValue。
    expect(find.widgetWithText(CopyValue, 'web'), findsOneWidget);
    expect(find.byType(CopyValue), findsNWidgets(2));
    expect(fake.calls, contains('networkList'));
  });

  testWidgets('键盘搜索展开父组，刷新不选择同名新网络', (tester) async {
    final layout = DesktopLayout();
    addTearDown(layout.dispose);
    await pump(tester, layout: layout);
    final builtin = find.text('内置资源');
    final bridge = find.widgetWithText(ListTile, 'bridge');
    expect(bridge, findsNothing);
    expect(find.text('1 项 · 1 项待核实'), findsWidgets);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    final search = find.byType(EditableText);
    expect(tester.widget<EditableText>(search).focusNode.hasFocus, isTrue);
    await tester.enterText(find.byType(TextField), '192.168.64.0');
    await tester.pumpAndSettle();
    expect(builtin, findsOneWidget);
    expect(bridge, findsOneWidget);
    expect(find.text('backend'), findsNothing);
    await tester.tap(bridge);
    await tester.pumpAndSettle();
    expect(find.text('关联容器'), findsOneWidget);
    fake.networkListResult = BridgeCommandResult(
      exitCode: 0,
      stdout: _networkListJson.replaceFirst(
        'native-bridge',
        'replacement-bridge',
      ),
      stderr: '',
    );
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    expect(find.text('关联容器'), findsNothing);
    expect(bridge, findsOneWidget);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(find.text('bridge'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, layout: layout);
    expect(builtin, findsOneWidget);
    expect(find.text('bridge'), findsNothing);
  });

  testWidgets('列表宽度和分组折叠从桌面偏好恢复', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const channel = MethodChannel('fixture/network-desktop-layout');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<String, Object?>? saved;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'save') {
        saved = Map<String, Object?>.from(call.arguments as Map);
      }
      return call.method == 'load' ? {'preferences': saved} : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final first = DesktopLayout(channel: channel);
    await pump(tester, layout: first);
    final divider = find.byType(PaneDivider);
    final defaultX = tester.getCenter(divider).dx;
    await tester.drag(divider, const Offset(120, 0));
    await tester.pumpAndSettle();
    final resizedX = tester.getCenter(divider).dx;
    expect(resizedX, greaterThan(defaultX));
    await tester.tap(find.text('待确认'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    first.dispose();
    final second = DesktopLayout(channel: channel);
    addTearDown(second.dispose);
    await second.restore();
    await pump(tester, layout: second);
    expect(tester.getCenter(divider).dx, resizedX);
    expect(find.widgetWithText(ListTile, 'backend'), findsNothing);
    second.reset();
    await tester.pumpAndSettle();
    expect(tester.getCenter(divider).dx, defaultX);
    expect(find.widgetWithText(ListTile, 'backend'), findsOneWidget);
  });

  testWidgets('按目录筛选时区分无归属与未核实', (tester) async {
    await pump(
      tester,
      readProtection: (_) async => {
        (kind: 'network', identity: 'native-backend'):
            const ResourceProtection(),
      },
    );
    await tester.tap(find.text('目录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('未关联'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'backend'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'bridge'), findsNothing);
    expect(find.text('筛选范围外有 1 项待核实'), findsOneWidget);
    await tester.tap(find.text('目录 · 未关联'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('归属待核实'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'bridge'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'backend'), findsNothing);
  });

  testWidgets('未就绪：全局未就绪占位', (tester) async {
    fake.binaryPath = null;
    final readiness = await _readyReadiness(fake);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NetworksPage(
            service: NetworkService(
              bridge: fake,
              containerService: ContainerService(bridge: fake),
            ),
            controller: readiness,
            onOpenRuntime: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('打开引导检查'), findsOneWidget);
    expect(find.text('bridge'), findsNothing);
  });
}

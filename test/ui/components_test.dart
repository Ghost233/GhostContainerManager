/// lib/ui/ 共享组件的 widget 测试（P0，issue #26）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ghost_container_manager/ui/colors.dart';
import 'package:ghost_container_manager/ui/components.dart';
import 'package:ghost_container_manager/ui/desktop_layout.dart';
import 'package:ghost_container_manager/ui/text.dart';

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.blue, useMaterial3: true),
    home: Scaffold(body: Center(child: child)),
  );
}

void main() {
  test('紧凑路径保留短路径和同尾长路径的区分目录', () {
    const short = '/parent/child/shop';
    const first = '/workspace/long-common-root/第一团队/测试环境/shared/shop';
    const second = '/workspace/long-common-root/第二团队/测试环境/shared/shop';
    expect(compactPathDisplay(short), short);
    expect(
      compactPathDisplay(first, peers: [second]),
      '…/第一团队/测试环境/shared/shop',
    );
    expect(
      compactPathDisplay(second, peers: [first]),
      '…/第二团队/测试环境/shared/shop',
    );
  });

  testWidgets('明暗选中行的名称、副行和状态达到正文对比度', (tester) async {
    double contrast(Color a, Color b) {
      final l1 = a.computeLuminance();
      final l2 = b.computeLuminance();
      return l1 >= l2 ? (l1 + 0.05) / (l2 + 0.05) : (l2 + 0.05) / (l1 + 0.05);
    }

    for (final brightness in Brightness.values) {
      for (final accent in [const Color(0xFF007AFF), const Color(0xFFFF2D55)]) {
        final theme = GcmColors.desktopTheme(brightness, accent);
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey((brightness, accent)),
            theme: theme,
            home: const Text('fixture'),
          ),
        );
        final context = tester.element(find.text('fixture'));
        final scheme = Theme.of(context).colorScheme;
        final surface = GcmColors.selectedRowSurface(context);
        for (final (name, color) in [
          ('名称', scheme.onSurface),
          ('镜像', GcmColors.textSecondary(context)),
          for (final state in [
            'running',
            'stopped',
            'starting',
            'failed',
            'unknown',
          ])
            (state, GcmColors.stateColorOf(context, state)),
        ]) {
          expect(
            contrast(color, surface),
            greaterThanOrEqualTo(4.5),
            reason: '$brightness $accent $name',
          );
        }
        expect(
          contrast(scheme.onPrimary, scheme.primary),
          greaterThanOrEqualTo(4.5),
        );
      }
    }
  });

  group('GcmColors', () {
    test('状态色语义映射运行/停止/合成/失败/未知', () {
      expect(GcmColors.stateRunning, const Color(0xFF196E2E));
      expect(GcmColors.stateTransition, const Color(0xFF7A5F00));
      // stopped/unknown 走次级文本语义，由 context 解析；此处验证映射函数存在。
      expect(GcmColors.stateColor('running'), GcmColors.stateRunning);
      expect(GcmColors.stateColor('stopping'), GcmColors.stateTransition);
      expect(GcmColors.stateColor('failed'), isNot(GcmColors.stateRunning));
    });
  });

  group('SectionCard', () {
    testWidgets('渲染标题与内容区', (tester) async {
      await tester.pumpWidget(
        _wrap(const SectionCard(title: '镜像列表', child: Text('内容'))),
      );
      expect(find.text('镜像列表'), findsOneWidget);
      expect(find.text('内容'), findsOneWidget);
    });

    testWidgets('可选操作行渲染在标题行', (tester) async {
      await tester.pumpWidget(
        _wrap(
          SectionCard(
            title: '配置',
            actions: [TextButton(onPressed: () {}, child: const Text('编辑'))],
            child: const Text('内容'),
          ),
        ),
      );
      expect(find.text('编辑'), findsOneWidget);
    });
  });

  group('CopyValue', () {
    testWidgets('显示标识值并可复制', (tester) async {
      String? clipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      await tester.pumpWidget(_wrap(const CopyValue(value: 'abc123def')));
      expect(find.text('abc123def'), findsOneWidget);
      await tester.tap(find.byKey(const Key('copy-value-abc123def')));
      await tester.pump();
      expect(clipboard, 'abc123def');
    });

    testWidgets('display 覆盖显示但复制原值', (tester) async {
      String? clipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      await tester.pumpWidget(
        _wrap(const CopyValue(value: 'full-value', display: 'full…')),
      );
      expect(find.text('full…'), findsOneWidget);
      await tester.tap(find.byKey(const Key('copy-value-full-value')));
      await tester.pump();
      expect(clipboard, 'full-value');
    });
  });

  group('MaskedValue', () {
    testWidgets('默认打码，切换显示明文并可复制', (tester) async {
      String? clipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      await tester.pumpWidget(_wrap(const MaskedValue(value: 'secret-token')));
      expect(find.text('secret-token'), findsNothing);
      expect(find.textContaining('⦿'), findsOneWidget);
      await tester.tap(find.byKey(const Key('masked-toggle')));
      await tester.pump();
      expect(find.text('secret-token'), findsOneWidget);
      await tester.tap(find.byKey(const Key('masked-copy')));
      await tester.pump();
      expect(clipboard, 'secret-token');
    });

    testWidgets('value 变化后自动重新打码且保持 Key(masked-toggle)', (tester) async {
      await tester.pumpWidget(_wrap(const MaskedValue(value: 'secret-one')));
      await tester.tap(find.byKey(const Key('masked-toggle')));
      await tester.pump();
      expect(find.text('secret-one'), findsOneWidget);

      await tester.pumpWidget(_wrap(const MaskedValue(value: 'secret-two')));
      await tester.pump();
      expect(find.text('secret-two'), findsNothing);
      expect(find.byKey(const Key('masked-toggle')), findsOneWidget);
      expect(find.textContaining('⦿'), findsOneWidget);
    });
  });

  group('DesktopLayout', () {
    test('reset() 仍向原生 channel 写入空偏好映射以清空 UserDefaults', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('gcm/desktop_layout_reset_test');
      final saved = <Map<Object?, Object?>>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'save') {
          saved.add(Map<Object?, Object?>.from(call.arguments as Map));
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final layout = DesktopLayout(channel: channel);
      addTearDown(layout.dispose);
      layout.setStoppedExpanded(true);
      await Future<void>.delayed(Duration.zero);
      expect(saved.last, {'stoppedExpanded': true});

      layout.reset();
      await Future<void>.delayed(Duration.zero);
      expect(saved.last, isEmpty);
    });
  });

  group('StateDot', () {
    testWidgets('运行态用语义运行色', (tester) async {
      await tester.pumpWidget(_wrap(const StateDot(state: 'running')));
      final dot = tester.widget<Container>(find.byKey(const Key('state-dot')));
      final decoration = dot.decoration as BoxDecoration?;
      expect(decoration?.color, GcmColors.stateRunning);
    });
    testWidgets('深色主题使用规范状态色', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark),
          home: const Scaffold(body: StateDot(state: 'running')),
        ),
      );
      final dot = tester.widget<Container>(find.byKey(const Key('state-dot')));
      expect((dot.decoration as BoxDecoration).color, const Color(0xFF30D158));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark),
          home: const Scaffold(body: StateDot(state: 'starting')),
        ),
      );
      final pending = tester.widget<Container>(
        find.byKey(const Key('state-dot')),
      );
      expect(
        (pending.decoration as BoxDecoration).color,
        const Color(0xFFFFD60A),
      );
    });
  });

  group('SidebarSection / CountBadge', () {
    testWidgets('分组标题渲染', (tester) async {
      await tester.pumpWidget(_wrap(const SidebarSection(title: '工作')));
      expect(find.text('工作'), findsOneWidget);
    });

    testWidgets('计数徽章显示数量并匹配错误前景色', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: GcmColors.desktopTheme(Brightness.light, null),
          home: Builder(
            builder: (context) => Scaffold(
              body: Row(
                children: [
                  const CountBadge(count: 3),
                  CountBadge(
                    count: 2,
                    tone: Theme.of(context).colorScheme.errorContainer,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('3'), findsOneWidget);
      final errorText = tester.widget<Text>(find.text('2'));
      expect(
        errorText.style?.color,
        Theme.of(tester.element(find.text('2'))).colorScheme.onErrorContainer,
      );
    });

    testWidgets('侧栏选中态在明暗主题下保持高对比度', (tester) async {
      double contrast(Color a, Color b) {
        final l1 = a.computeLuminance();
        final l2 = b.computeLuminance();
        return l1 >= l2 ? (l1 + 0.05) / (l2 + 0.05) : (l2 + 0.05) / (l1 + 0.05);
      }

      for (final brightness in Brightness.values) {
        for (final accent in [
          const Color(0xFF007AFF),
          const Color(0xFFFF2D55),
          const Color(0xFFFFFFFF),
          const Color(0xFF000000),
        ]) {
          await tester.pumpWidget(
            MaterialApp(
              key: ValueKey(('sidebar', brightness, accent)),
              theme: GcmColors.desktopTheme(brightness, accent),
              home: const Text('item'),
            ),
          );
          final context = tester.element(find.text('item'));
          final sidebar = GcmColors.surfaceSidebar(context);
          final overlay = GcmColors.sidebarSelectedSurface(context);
          final blended = Color.alphaBlend(overlay, sidebar);
          expect(
            contrast(Theme.of(context).colorScheme.onSurface, blended),
            greaterThanOrEqualTo(4.5),
            reason: '$brightness $accent',
          );
        }
      }
    });

    testWidgets('SectionCard 在窄宽和双倍文字下带操作不溢出', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 480);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await tester.pumpWidget(
        MaterialApp(
          theme: GcmColors.desktopTheme(Brightness.dark, null),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: SectionCard(
                title: '较长的语义卡片标题用于检查换行与溢出',
                actions: [
                  OutlinedButton(onPressed: () {}, child: const Text('刷新')),
                ],
                child: const Text('正文内容'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('text helpers', () {
    test('formatBytes / formatDuration', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1536 * 1024), '1.5 MB');
      expect(formatDuration(const Duration(seconds: 65)), contains('1'));
    });
  });
}

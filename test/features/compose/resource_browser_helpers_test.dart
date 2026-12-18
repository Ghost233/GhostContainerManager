import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/resource_browser.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';

class _LifecycleProbe extends StatefulWidget {
  const _LifecycleProbe({required this.label, required this.onInit});

  final String label;
  final VoidCallback onInit;

  @override
  State<_LifecycleProbe> createState() => _LifecycleProbeState();
}

class _LifecycleProbeState extends State<_LifecycleProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => Center(child: Text(widget.label));
}

void main() {
  test('formatBytes handles null, zero, and binary units cleanly', () {
    expect(formatBytes(null), '未知');
    expect(formatBytes(0), '0 B');
    expect(formatBytes(512), '512 B');
    expect(formatBytes(1024), '1.0 KB');
    expect(formatBytes(1536 * 1024), '1.5 MB');
    expect(formatBytes(2 * 1024 * 1024 * 1024), '2.0 GB');
  });

  testWidgets('KeyValueRow copies value and avoids overflow at 200% scale', (
    tester,
  ) async {
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: SizedBox(
              width: 240,
              child: KeyValueRow(
                label: '很长的标签名',
                value: 'sha256:abcdef1234567890abcdef1234567890',
                mono: true,
                copyable: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(
      find.byKey(
        const Key('copy-value-sha256:abcdef1234567890abcdef1234567890'),
      ),
    );
    await tester.pumpAndSettle();
    expect(copied, 'sha256:abcdef1234567890abcdef1234567890');
  });

  testWidgets('DetailTabScaffold mounts tabs lazily and switches cleanly', (
    tester,
  ) async {
    final initialized = <String>[];
    var active = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => DetailTabScaffold(
              title: 'sample-resource',
              subtitle: 'Pod',
              selectedIndex: active,
              onTabChanged: (index) => setState(() => active = index),
              actions: const [
                OutlinedButton(onPressed: null, child: Text('操作')),
              ],
              tabs: [
                DetailTab(
                  label: '概览',
                  child: _LifecycleProbe(
                    label: 'overview-body',
                    onInit: () => initialized.add('overview'),
                  ),
                ),
                DetailTab(
                  label: '日志',
                  child: _LifecycleProbe(
                    label: 'logs-body',
                    onInit: () => initialized.add('logs'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(initialized, ['overview']);
    expect(find.text('overview-body'), findsOneWidget);
    expect(find.text('logs-body'), findsNothing);

    await tester.tap(find.text('日志'));
    await tester.pump();
    expect(active, 1);
    expect(initialized, ['overview', 'logs']);
    expect(find.text('logs-body'), findsOneWidget);
  });

  testWidgets(
    'ResourceBrowser keeps builtin first collapsed and supports arrow keys without breaking Tab or Cmd+F',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const rows = [
        ResourceRow(
          id: 'net-builtin',
          name: 'bridge',
          type: 'bridge',
          protection: ResourceProtection(builtin: true),
        ),
        ResourceRow(
          id: 'net-1',
          name: 'alpha-net',
          type: 'bridge',
          protection: ResourceProtection(inUse: true),
        ),
        ResourceRow(
          id: 'net-2',
          name: 'beta-net',
          type: 'bridge',
          protection: ResourceProtection(eligible: true),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResourceBrowser(
              page: '网络',
              rows: rows,
              empty: const Text('空'),
              detail: (row, _) => Center(child: Text('detail:${row.id}')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // builtin is ordered first and collapsed by default.
      final builtinY = tester.getTopLeft(find.text('内置资源')).dy;
      final inUseY = tester.getTopLeft(find.text('使用中')).dy;
      expect(builtinY, lessThan(inUseY));
      expect(find.byKey(const ValueKey('net-builtin')), findsNothing);
      expect(find.text('alpha-net'), findsOneWidget);

      // Focus search with Cmd+F.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      final search = find.widgetWithText(TextField, '搜索网络');
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);

      // ArrowDown / ArrowUp navigates visible expanded rows.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(find.text('detail:net-1'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(find.text('detail:net-2'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(find.text('detail:net-1'), findsOneWidget);

      // Tab still moves focus out of the search field.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isFalse);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );
}

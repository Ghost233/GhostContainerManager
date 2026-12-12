import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/projects/reclamation_page.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_service.dart';

const firstDirectory = '/workspace/带有空格和很长的中文项目目录/demo';
const secondDirectory = '/workspace/second/demo';
const failedDirectory = '/workspace/第三个目录';
final firstId = 'a' * 64;
final secondId = 'b' * 64;

class ReclamationFixture implements ProjectService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final usage = Completer<({int? images, int? volumes})>();
  bool failRegistration = false;
  bool emptyRegistration = false;

  @override
  Future<({int? images, int? volumes})> reclamationDiskUsage() => usage.future;

  @override
  Future<List<String>> registeredCleanupDirectories() async {
    if (failRegistration) {
      throw StateError('test details must not be displayed');
    }
    return emptyRegistration
        ? []
        : [firstDirectory, secondDirectory, failedDirectory];
  }

  @override
  Future<Map<String, Object?>> previewDirectoryCleanup({
    required String path,
    required CleanupPreviewMode mode,
    KubernetesService? kubernetes,
  }) async {
    if (path == failedDirectory) throw StateError('internal error');
    final identity = path == firstDirectory ? firstId : secondId;
    return {
      'path': path,
      'directoryStatus': 'available',
      'retained': <Map<String, Object?>>[
        {
          'kind': 'container',
          'identity': identity,
          'reference': 'same-name',
          'reason': 'dependency',
        },
      ],
    };
  }

  @override
  Future<({List<Map<String, Object?>> records, bool incomplete})>
  reclamationRecords() async => (
    records: [
      {
        'source': 'automaticHistory',
        'reference': 'demo:old',
        'imageId': 'sha256:$firstId',
        'project': firstDirectory,
        'result': 'tagRemoved',
        'reason': 'verifiedReplacement',
        'time': '2026-10-23T14:25:00Z',
      },
      {
        'source': 'desktop',
        'planId': 'desktop-plan',
        'reference': 'database',
        'path': secondDirectory,
        'id': secondId,
        'status': 'skipped',
        'reason': 'dependency',
        'time': '2026-10-23T14:24:00Z',
      },
      {'source': 'mcp', 'reference': 'image:old', 'result': 'failed'},
      {'source': 'preauthorized', 'reference': 'worker', 'status': 'pending'},
    ],
    incomplete: false,
  );
}

Finder tile(String title) => find.byWidgetPredicate(
  (widget) => widget is ExpansionTile && (widget.title as Text).data == title,
);

Future<void> pumpPage(WidgetTester tester, ReclamationFixture service) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: ReclamationPage(service: service)),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('盘点先于占用显示；搜索按身份保留父目录和异常，清除后恢复折叠', (tester) async {
    final service = ReclamationFixture();
    await pumpPage(tester, service);
    expect(find.text('镜像占用 读取中…'), findsOneWidget);
    expect(find.text(firstDirectory), findsOneWidget);
    expect(find.text('same-name'), findsNothing);
    await tester.tap(tile(firstDirectory));
    await tester.pumpAndSettle();
    expect(find.text('same-name'), findsOneWidget);

    final search = find.byType(TextField);
    await tester.enterText(search, secondId);
    await tester.pumpAndSettle();
    expect(find.text(firstDirectory), findsNothing);
    expect(find.text(secondDirectory), findsOneWidget);
    expect(find.text('无法检查目录'), findsOneWidget);
    expect(find.text('same-name'), findsOneWidget);

    // Tab traverses from the search field to the matching directory’s row.
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final focused = FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<ListTile>();
      if ((focused?.title as Text?)?.data == 'same-name') break;
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: tile('same-name'), matching: find.text(secondId)),
      findsOneWidget,
    );
    expect(find.text(firstId), findsNothing);
    expect(find.text('仍有依赖引用（dependency）'), findsOneWidget);

    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(find.text(firstDirectory), findsOneWidget);
    expect(find.text('same-name'), findsOneWidget);
    expect(find.text(secondId), findsNothing);
    service.usage.complete((images: 0, volumes: null));
    await tester.pumpAndSettle();
    expect(find.text('镜像占用 0 B'), findsOneWidget);
    expect(find.text('卷占用 未知'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('记录保留来源和结果，空间变化未知，读取错误与空列表区分', (tester) async {
    final service = ReclamationFixture()..failRegistration = true;
    await pumpPage(tester, service);
    expect(find.textContaining('无法读取已登记目录'), findsOneWidget);
    expect(find.text('暂无已登记目录'), findsNothing);
    expect(find.textContaining('test details'), findsNothing);
    service.failRegistration = false;
    service.emptyRegistration = true;
    await tester.tap(find.byTooltip('刷新回收页'));
    await tester.pumpAndSettle();
    expect(find.text('暂无已登记目录'), findsOneWidget);
    await tester.tap(find.text('回收记录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('仅移除标签 · 自动回收'), findsOneWidget);
    expect(find.textContaining('已跳过 · 桌面'), findsOneWidget);
    expect(find.textContaining('失败 · MCP'), findsOneWidget);
    expect(find.textContaining('待核对 · 预授权回收'), findsOneWidget);
    await tester.tap(tile('demo:old'));
    await tester.pumpAndSettle();
    expect(find.text('资源身份：sha256:$firstId'), findsOneWidget);
    expect(find.text('记录原因：已核对替代版本与引用（verifiedReplacement）'), findsOneWidget);
    expect(find.text('保护检查：已核对替代版本与引用'), findsOneWidget);
    expect(find.text('空间变化：未知'), findsOneWidget);
  });
}

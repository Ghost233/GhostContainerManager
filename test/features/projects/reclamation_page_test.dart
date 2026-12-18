import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/projects/reclamation_page.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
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
  int globalHistoryRevision = 0;
  List<String>? customDirectories;
  Future<Map<String, Object?>> Function(String path)? onPreview;
  final List<List<CleanupHistoryApproval>> batchApprovals = [];

  @override
  Future<DirectoryCleanupPolicy> readDirectoryCleanupPolicy(
    String path,
  ) async => DirectoryCleanupPolicy(
    path: path,
    directoryIdentity: 'fixture',
    workspacePreauthorization: null,
    treePreauthorization: false,
    longTermRetention: false,
    inheritedFrom: null,
    imageHistoryGlobalRevision: globalHistoryRevision,
    imageHistoryRevision: 0,
  );

  @override
  Future<void> setImageHistoryGlobalEnabled(bool enabled) async {
    if (enabled != globalHistoryRevision.isEven) globalHistoryRevision++;
  }

  @override
  Future<List<Map<String, Object?>>> planCleanupHistoryBatch(
    List<String> paths,
  ) async => [
    for (var i = 0; i < paths.length; i++)
      {
        'path': paths[i],
        'planId': 'plan-$i',
        'candidates': [
          {
            'id': 'cand-$i',
            'reference': 'old-task-$i',
            'action': 'removeStoppedContainer',
            'reason': 'eligible',
          },
          {
            'id': 'unseen-$i',
            'reference': 'unseen-task-$i',
            'action': 'removeStoppedContainer',
            'reason': 'eligible',
          },
        ],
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
      for (final item in approvals)
        {'path': item.path, 'deleted': item.approved},
    ];
  }

  @override
  Future<({int? images, int? volumes})> reclamationDiskUsage() => usage.future;

  @override
  Future<List<String>> registeredCleanupDirectories() async {
    if (failRegistration) {
      throw StateError('test details must not be displayed');
    }
    if (customDirectories case final dirs?) return dirs;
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
    if (onPreview case final handler?) return handler(path);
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

  testWidgets('并发上限为 3 且渐进更新，单目录加载不阻塞其他目录操作，并透出真实错误', (tester) async {
    final completers = <String, Completer<Map<String, Object?>>>{};
    var inFlight = 0;
    var maxInFlight = 0;
    final dirs = [for (var i = 0; i < 5; i++) '/workspace/dir-$i'];
    final service = ReclamationFixture()
      ..customDirectories = dirs
      ..onPreview = (path) {
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        final c = Completer<Map<String, Object?>>();
        completers[path] = c;
        return c.future.whenComplete(() => inFlight--);
      };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ReclamationPage(service: service)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(maxInFlight, 3);
    expect(inFlight, 3);

    // 完成第 0 个目录（成功）与第 1 个目录（失败），第 2 个目录保持加载中。
    completers[dirs[0]]!.complete({
      'path': dirs[0],
      'directoryStatus': 'available',
      'retained': <Map<String, Object?>>[],
    });
    completers[dirs[1]]!.completeError(StateError('daemon socket broken'));
    await tester.pump();
    await tester.pump();
    expect(maxInFlight, 3);

    // 展开已完成的第 0 个目录，按钮立即可点击（不被其他加载中目录禁用）。
    await tester.tap(tile(dirs[0]));
    await tester.pump();
    final openBtn = tester.widget<TextButton>(
      find.byKey(Key('open-cleanup-${dirs[0]}')),
    );
    expect(openBtn.onPressed, isNotNull);

    // 失败的第 1 个目录清楚展示真实错误信息与重试入口。
    expect(find.textContaining('daemon socket broken'), findsOneWidget);
    expect(find.text('重试检查'), findsOneWidget);

    // 释放剩余 completer 结束加载。
    for (final dir in dirs.skip(2)) {
      completers[dir]?.complete({'path': dir, 'directoryStatus': 'available'});
      await tester.pump();
    }
    await tester.pumpAndSettle();
  });

  testWidgets('页头全局 A 级开关可切换；仅 A 级候选可跨目录批量勾选与批准；记录支持来源筛选', (tester) async {
    final service = ReclamationFixture()
      ..customDirectories = ['/workspace/a', '/workspace/b']
      ..onPreview = (path) async {
        final idx = path.endsWith('a') ? 0 : 1;
        return {
          'path': path,
          'directoryStatus': 'available',
          'confirmationRequired': [
            {
              'id': 'cand-$idx',
              'reference': 'old-task-$idx',
              'kind': 'container',
              'action': 'removeStoppedContainer',
            },
            {
              'id': 'vol-$idx',
              'reference': 'data-vol-$idx',
              'kind': 'volume',
              'action': 'removeVolume',
            },
          ],
        };
      };
    await pumpPage(tester, service);

    // 页头全局 A 级自动回收开关默认开启，可切换关闭。
    final toggleFinder = find.byKey(
      const Key('reclamation-global-auto-reclaim'),
    );
    expect(tester.widget<Switch>(toggleFinder).value, isTrue);
    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(service.globalHistoryRevision, 1);
    expect(tester.widget<Switch>(toggleFinder).value, isFalse);

    // 展开目录 a，仅 A 级容器有批量复选框，C 级卷无复选框。
    await tester.tap(tile('/workspace/a'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('batch-select-/workspace/a-cand-0')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('batch-select-/workspace/a-vol-0')),
      findsNothing,
    );

    // 勾选跨目录全选 A 级候选并批量回收。
    await tester.tap(find.text('全选 A 级候选（2）'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('reclamation-batch-approve')));
    await tester.pumpAndSettle();
    expect(find.text('批准跨目录历史清理'), findsOneWidget);
    // 未在预览中展示过的 unseen 候选不得出现在批准列表。
    expect(find.text('unseen-task-0'), findsNothing);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '暂时保留'))
          .autofocus,
      isTrue,
    );
    await tester.tap(find.text('回收已选（2）'));
    await tester.pumpAndSettle();
    expect(service.batchApprovals, hasLength(1));
    expect(
      [
        for (final a in service.batchApprovals.single) [a.path, ...a.approved],
      ],
      [
        ['/workspace/a', 'cand-0'],
        ['/workspace/b', 'cand-1'],
      ],
    );
    expect(find.text('最近批量回收结果'), findsOneWidget);

    // 回收记录来源筛选。
    await tester.tap(find.text('回收记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'MCP'));
    await tester.pumpAndSettle();
    expect(find.text('image:old'), findsOneWidget);
    expect(find.text('demo:old'), findsNothing);
  });

  testWidgets('容忍非 String 的 row id，且全选 A 级候选仅作用于当前筛选可见行', (tester) async {
    final service = ReclamationFixture()
      ..customDirectories = ['/workspace/a']
      ..onPreview = (path) async => {
        'path': path,
        'directoryStatus': 'available',
        'confirmationRequired': [
          {
            'id': 12345,
            'reference': 'malformed-row',
            'kind': 'container',
            'action': 'removeStoppedContainer',
          },
          {
            'id': 'cand-alpha',
            'reference': 'alpha-old',
            'kind': 'container',
            'action': 'removeStoppedContainer',
          },
          {
            'id': 'cand-beta',
            'reference': 'beta-old',
            'kind': 'container',
            'action': 'removeStoppedContainer',
          },
        ],
      };
    await pumpPage(tester, service);
    expect(tester.takeException(), isNull);
    expect(find.text('全选 A 级候选（2）'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pumpAndSettle();
    expect(find.text('全选 A 级候选（1）'), findsOneWidget);

    await tester.tap(find.text('全选 A 级候选（1）'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(find.text('全选 A 级候选（2）'), findsOneWidget);
    expect(find.text('批量回收已选（1）'), findsOneWidget);
  });

  testWidgets('搜索框在 IME 组合输入时按 Escape 透传且不清空输入', (tester) async {
    final service = ReclamationFixture()..customDirectories = ['/workspace/a'];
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
          child: Scaffold(body: ReclamationPage(service: service)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final search = find.byType(TextField);
    await tester.tap(search);
    await tester.pump();
    final controller = tester.widget<TextField>(search).controller!;
    controller.value = const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(parentSawEscapeDown, 1);
    expect(controller.text, 'ni');

    controller.value = const TextEditingValue(
      text: '你',
      selection: TextSelection.collapsed(offset: 1),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(parentSawEscapeDown, 1);
    expect(controller.text, isEmpty);
  });
}

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/kubernetes/kubernetes_page.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

void main() {
  late Directory project;
  late DirectoryRegistry registry;
  late File manifest;

  setUp(() async {
    final storage = await Directory('.tooling').create(recursive: true);
    project = await storage.createTemp('gcm88-widget-');
    registry = DirectoryRegistry(File('${project.path}/registry.json'));
    final workspace = await registry.canonicalPath(project.absolute.path);
    manifest = File('$workspace/job.yaml');
    await manifest.writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check}
spec:
  template:
    spec:
      restartPolicy: Never
      containers: [{name: check, image: busybox:1.37.0}]
''');
  });
  tearDown(() => project.delete(recursive: true));

  testWidgets('desktop cancels the displayed run and shows cleanup', (
    tester,
  ) async {
    final session = _Session();
    final service = KubernetesService(
      open: () async => session,
      directoryRegistry: registry,
      testObservationInterval: const Duration(days: 1),
    );
    addTearDown(service.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KubernetesPage(service: service)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('运行工作区测试'));
    await tester.pumpAndSettle();
    final dialogFields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(dialogFields.at(0), manifest.parent.path);
    await tester.enterText(dialogFields.at(1), manifest.path);
    Future<void> press(String action, String status) async {
      await tester.runAsync(() async {
        await tester.tap(find.text(action));
        for (var i = 0; i < 150 && find.text(status).evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 17));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(
        find.text(status),
        findsOneWidget,
        reason: tester
            .widgetList<SelectableText>(find.byType(SelectableText))
            .map((item) => item.data)
            .toString(),
      );
    }

    await press('运行', '已提交');
    await press('取消本轮', '已取消');
    expect(find.text('原对象已不存在'), findsOneWidget);
    expect(session.cancelled, isTrue);
    expect(session.deleted, isTrue);
    expect(find.text('取消本轮'), findsNothing);
  });

  testWidgets(
    'desktop submits to the context namespace and reads the final Pod logs',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(640, 580);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final session = _Session();
      final service = KubernetesService(
        open: () async => session,
        directoryRegistry: registry,
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(body: KubernetesPage(service: service)),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> finish(Future<void> Function() act, Finder until) async {
        await tester.runAsync(() async {
          await act();
          for (var i = 0; i < 150; i++) {
            await tester.pump(const Duration(milliseconds: 17));
            if (until.evaluate().isNotEmpty) return;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pumpAndSettle();
        expect(until, findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      await tester.tap(find.byTooltip('运行工作区测试'));
      await tester.pumpAndSettle();
      expect(find.text('工作区测试'), findsOneWidget);
      final fields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), manifest.parent.path);
      await tester.enterText(fields.at(1), manifest.path);
      final keep = find.text('保留本轮测试结果');
      await tester.ensureVisible(keep);
      await tester.tap(keep);
      await tester.pumpAndSettle();
      await finish(() => tester.tap(find.text('运行')), find.text('已提交'));
      expect(find.text('保留停止后仍存在的 Job 和已结束的 Pod，可查看其可用日志。'), findsOneWidget);
      expect(session.submitted?['metadata']['namespace'], 'workspace');
      expect(session.logReads, 0);

      Finder errorText(String message) => find.byWidgetPredicate(
        (widget) =>
            widget is SelectableText &&
            (widget.data?.startsWith(message) ?? false),
      );
      await finish(() => tester.tap(find.text('运行')), errorText('工作区忙'));
      session.disconnected = true;
      await finish(() => tester.tap(find.text('运行')), errorText('状态暂无法确认'));
      await finish(() => tester.tap(find.text('查看状态')), find.text('状态暂无法确认'));
      session.disconnected = false;
      session.retried = true;
      await finish(
        () => tester.tap(find.text('查看状态')),
        find.text('old-attempt'),
      );
      expect(find.text('运行中'), findsOneWidget);
      expect(find.text('最终 Pod · Failed'), findsNothing);

      session.complete = true;
      await finish(
        () => tester.tap(find.text('查看状态')),
        find.text('最终 Pod · Succeeded'),
      );
      expect(find.text('old-attempt'), findsOneWidget);
      expect(session.logReads, 0);
      final viewLogs = find.text('查看日志').last;
      await tester.ensureVisible(viewLogs);
      await tester.pumpAndSettle();
      await finish(() => tester.tap(viewLogs), find.text('fixture stdout'));
      expect(session.logReads, 1);

      session.complete = false;
      session.retried = false;
      session.startupFailed = true;
      await finish(() => tester.tap(find.text('查看状态')), find.text('测试启动失败'));
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectableText &&
              (widget.data?.contains('ErrImageNeverPull') ?? false),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('最终 Pod'), findsNothing);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('工作区测试'), findsNothing);
    },
  );

  testWidgets('desktop opens each sequential result Pod log', (tester) async {
    final original = await tester.runAsync(manifest.readAsString);
    await tester.runAsync(
      () => manifest.writeAsString(
        original!.replaceFirst('spec:', 'spec:\n  completions: 2'),
      ),
    );
    final session = _Session();
    final service = KubernetesService(
      open: () async => session,
      directoryRegistry: registry,
      testObservationInterval: const Duration(days: 1),
    );
    addTearDown(service.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KubernetesPage(service: service)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('运行工作区测试'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), manifest.parent.path);
    await tester.enterText(fields.at(1), manifest.path);

    Future<void> press(Finder action, String text) async {
      final result = find.text(text);
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(action);
        for (var i = 0; i < 150 && result.evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 17));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(result, findsOneWidget);
    }

    await press(find.text('运行'), '已提交');
    session.complete = true;
    await press(find.text('查看状态'), 'second-success');
    expect(find.text('test-attempt'), findsOneWidget);
    expect(find.textContaining('最终 Pod'), findsNothing);
    final buttons = find.text('查看日志');
    expect(buttons, findsNWidgets(2));
    await press(buttons.first, 'fixture stdout');
    await press(buttons.last, 'second stdout');
    expect(session.logReads, 2);
  });
}

class _Session
    implements
        KubernetesWriteSession,
        KubernetesLogSession,
        KubernetesTestStopSession {
  bool cancelled = false;
  bool deleted = false;
  Map<String, dynamic>? submitted;
  bool complete = false;
  bool retried = false;
  bool startupFailed = false;
  bool disconnected = false;
  int logReads = 0;
  bool get sequential => submitted?['spec']['completions'] == 2;

  @override
  KubernetesTarget get target => KubernetesTarget(
    context: 'test',
    server: Uri.parse('https://127.0.0.1'),
    id: 'test-cluster',
  );

  @override
  String get defaultNamespace => 'workspace';

  Map<String, dynamic> get namespace => {
    'metadata': {'name': defaultNamespace, 'uid': 'workspace-uid'},
    'status': {'phase': 'Active'},
  };

  Map<String, dynamic> get job => {
    ...submitted!,
    'metadata': {
      ...submitted!['metadata'] as Map<String, dynamic>,
      'uid': 'job-uid',
      'resourceVersion': '1',
    },
    'status': {
      if (startupFailed) 'failed': 1,
      if (complete && sequential) 'succeeded': 2,
      'conditions': [
        if (complete) {'type': 'Complete', 'status': 'True'},
        if (cancelled) {'type': 'Suspended', 'status': 'True'},
        if (startupFailed)
          {
            'type': 'Failed',
            'status': 'True',
            'reason': 'BackoffLimitExceeded',
          },
      ],
    },
  };

  Map<String, dynamic> get pod => {
    'metadata': {
      'namespace': defaultNamespace,
      'name': 'test-attempt',
      'creationTimestamp': '2026-12-03T00:00:02Z',
      'uid': 'pod-uid',
      'ownerReferences': [
        {
          'apiVersion': 'batch/v1',
          'kind': 'Job',
          'name': job['metadata']['name'],
          'uid': 'job-uid',
          'controller': true,
        },
      ],
    },
    if (startupFailed)
      'spec': {
        'containers': [
          {'name': 'check'},
        ],
      },
    'status': {
      'phase': startupFailed ? 'Failed' : 'Succeeded',
      if (startupFailed)
        'containerStatuses': [
          {
            'name': 'check',
            'restartCount': 0,
            'state': {
              'waiting': {'reason': 'ErrImageNeverPull'},
            },
          },
        ],
    },
  };

  Map<String, dynamic> get retry => {
    'metadata': {
      ...pod['metadata'] as Map<String, dynamic>,
      'name': 'old-attempt',
      'uid': 'old-uid',
      'creationTimestamp': '2026-12-03T00:00:01Z',
    },
    'status': {'phase': 'Failed'},
  };

  Map<String, dynamic> get second => {
    ...pod,
    'metadata': {
      ...pod['metadata'] as Map<String, dynamic>,
      'name': 'second-success',
      'uid': 'second-uid',
      'creationTimestamp': '2026-12-03T00:00:03Z',
    },
  };

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    return switch (uri.path) {
      '/api/v1/namespaces' => {
        'metadata': <String, dynamic>{},
        'items': <dynamic>[],
      },
      '/api/v1/namespaces/workspace' => namespace,
      '/api/v1/namespaces/workspace/pods' => {
        'metadata': <String, dynamic>{},
        'items': [
          if (retried) retry,
          if (complete || startupFailed) pod,
          if (complete && sequential) second,
        ],
      },
      '/api/v1/namespaces/workspace/pods/test-attempt' => pod,
      '/api/v1/namespaces/workspace/pods/second-success' => second,
      '/api/v1/namespaces/workspace/services' => {
        'metadata': <String, dynamic>{},
        'items': <dynamic>[],
      },
      _ when uri.path.startsWith('/apis/batch/v1/namespaces/workspace/jobs/') =>
        disconnected
            ? throw const GcmException(GcmErrorCode.timeout, '测试查询超时。')
            : deleted
            ? throw const GcmException(GcmErrorCode.notFound, 'Job absent')
            : job,
      _ => throw StateError(path),
    };
  }

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    expect(path, '/apis/batch/v1/namespaces/workspace/jobs');
    submitted = body;
    return job;
  }

  @override
  Future<Map<String, dynamic>> apply(String path, Map<String, dynamic> body) =>
      throw StateError(path);

  @override
  Future<void> suspendTestJob(
    String path,
    String uid,
    String version,
    String runId,
  ) async {
    expect(uid, 'job-uid');
    submitted!['metadata']['annotations'] = {
      KubernetesTestCancellationOperations.annotation: runId,
    };
    submitted!['spec']['suspend'] = true;
    cancelled = true;
  }

  @override
  Future<void> deleteTestObject(
    String path,
    String uid,
    String? resourceVersion,
  ) async {
    expect(uid, 'job-uid');
    deleted = true;
  }

  @override
  Future<String> readLog(String path) async {
    if (Uri.parse(path).path ==
        '/api/v1/namespaces/workspace/pods/second-success/log') {
      logReads++;
      return 'second stdout';
    }
    expect(
      Uri.parse(path).path,
      '/api/v1/namespaces/workspace/pods/test-attempt/log',
    );
    logReads++;
    return 'fixture stdout';
  }

  @override
  void close() {}
}

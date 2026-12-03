import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/kubernetes/kubernetes_page.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

import '../support/kubernetes_joint_fixture.dart';

void main() {
  testWidgets('desktop binds a pending Service and refreshes its readiness', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 580);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final (fixture, manifest) = (await tester.runAsync(() async {
      final storage = await Directory('.tooling').create(recursive: true);
      final fixture = await storage.createTemp('gcm95-widget-');
      final project = await Directory('${fixture.absolute.path}/工作区-联测')
          .create();
      final manifest = await File('${project.path}/service.yaml')
          .writeAsString('''
apiVersion: v1
kind: Service
metadata: {name: api, namespace: project-a}
spec:
  ports: [{port: 80}]
''');
      return (fixture, manifest);
    }))!;
    addTearDown(() => fixture.delete(recursive: true));
    final cluster = JointTestCluster();
    final service = KubernetesService(
      open: () async => cluster,
      directoryRegistry: DirectoryRegistry(
        File('${fixture.path}/registry.json'),
      ),
    );
    addTearDown(service.dispose);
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
    Future<void> act(Future<void> Function() action, Finder until) async {
      await tester.runAsync(() async {
        await action();
        for (var i = 0; i < 150 && until.evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 17));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(until, findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    await act(() => tester.tap(find.byTooltip('联测组')), find.text('暂无联测组'));
    await tester.tap(find.text('绑定成员'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '跨工作区联测');
    await tester.enterText(fields.at(1), 'api');
    await tester.enterText(fields.at(2), manifest.parent.path);
    await tester.enterText(fields.at(3), manifest.path);
    await act(() => tester.tap(find.text('绑定')), find.text('等待所属工作区启动'));
    expect(cluster.writes, 0);
    await act(() async {
      await service.startWorkspaceServices(
        directory: manifest.parent.path,
        files: [manifest.path],
      );
      await tester.tap(find.byTooltip('刷新联测状态'));
    }, find.text('暂无就绪端点'));
    await act(() async {
      cluster.endpoints['project-a'] = cluster.slice(
        'project-a',
        'project-a-service',
      );
      await tester.pump(const Duration(seconds: 4));
    }, find.text('联测组就绪'));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });
}

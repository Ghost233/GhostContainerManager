import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/kubernetes/kubernetes_page.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

import '../support/kubernetes_joint_fixture.dart';

void main() {
  testWidgets('desktop requires confirmation to register a public namespace', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 580);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final temporary = (await tester.runAsync(() async {
      return (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm-public-widget-');
    }))!;
    addTearDown(() => temporary.delete(recursive: true));
    final storage = File('${temporary.path}/registry.json');
    final cluster = JointTestCluster()
      ..namespace('shared-storage', 'shared-uid');
    final service = KubernetesService(
      open: () async => cluster,
      directoryRegistry: DirectoryRegistry(storage),
    );
    addTearDown(service.dispose);
    await tester.runAsync(() async {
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
      for (
        var i = 0;
        i < 100 && find.text('shared-storage').evaluate().isEmpty;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
      expect(await storage.exists(), isFalse);
    });
    await tester.tap(find.text('shared-storage'));
    await tester.pumpAndSettle();
    final register = find.text('登记为公共区');
    expect(register, findsOneWidget);
    await tester.tap(register);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('确认登记'), findsNothing);
    await tester.runAsync(() async => expect(await storage.exists(), isFalse));
    await tester.runAsync(() async {
      await tester.tap(register);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认登记'));
      final progress = find.byType(LinearProgressIndicator);
      for (
        var i = 0;
        i < 250 &&
            (progress.evaluate().isNotEmpty ||
                find.text('公共区').evaluate().isEmpty);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 17));
      }
      expect(find.text('公共区'), findsOneWidget);
      expect(progress, findsNothing);
    });
    await tester.pumpAndSettle();
    expect(find.text('公共区'), findsOneWidget);
    expect(register, findsNothing);
    final unregister = find.text('解除公共区登记');
    expect(unregister, findsOneWidget);
    await tester.tap(unregister);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('公共区'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(unregister);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认解除'));
      final progress = find.byType(LinearProgressIndicator);
      for (
        var i = 0;
        i < 250 &&
            (progress.evaluate().isNotEmpty || register.evaluate().isEmpty);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 17));
      }
      expect(register, findsOneWidget);
      expect(progress, findsNothing);
    });
    await tester.pumpAndSettle();
    expect(unregister, findsNothing);
    expect(cluster.writes, 0);
    expect(tester.takeException(), isNull);
  });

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

  testWidgets(
    'desktop unbinds a workspace member and deletes a joint test group with confirmation',
    (tester) async {
      final (fixture, manifestA, manifestB) = (await tester.runAsync(() async {
        final storage = await Directory('.tooling').create(recursive: true);
        final fixture = await storage.createTemp('gcm-joint-unbind-');
        final dirA = await Directory('${fixture.absolute.path}/ws-a').create();
        final dirB = await Directory('${fixture.absolute.path}/ws-b').create();
        final fileA = await File('${dirA.path}/service.yaml').writeAsString('''
apiVersion: v1
kind: Service
metadata: {name: api, namespace: ns-a}
spec: {ports: [{port: 80}]}
''');
        final fileB = await File('${dirB.path}/service.yaml').writeAsString('''
apiVersion: v1
kind: Service
metadata: {name: worker, namespace: ns-b}
spec: {ports: [{port: 80}]}
''');
        return (fixture, fileA, fileB);
      }))!;
      addTearDown(() => fixture.delete(recursive: true));
      final cluster = JointTestCluster();
      final registry = DirectoryRegistry(File('${fixture.path}/registry.json'));
      final service = KubernetesService(
        open: () async => cluster,
        directoryRegistry: registry,
      );
      addTearDown(service.dispose);
      await tester.runAsync(() async {
        await service.bindJointTestMember(
          group: 'team-alpha',
          targetId: cluster.targetId,
          service: 'api',
          directory: manifestA.parent.path,
          manifest: manifestA.path,
        );
        await service.bindJointTestMember(
          group: 'team-alpha',
          targetId: cluster.targetId,
          service: 'worker',
          directory: manifestB.parent.path,
          manifest: manifestB.path,
        );
        await service.bindJointTestMember(
          group: 'team-beta',
          targetId: cluster.targetId,
          service: 'api',
          directory: manifestA.parent.path,
          manifest: manifestA.path,
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: KubernetesPage(service: service)),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> waitFor(Finder finder) async {
        await tester.runAsync(() async {
          for (var i = 0; i < 150 && finder.evaluate().isEmpty; i++) {
            await tester.pump(const Duration(milliseconds: 17));
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
        });
        await tester.pumpAndSettle();
        expect(finder, findsWidgets);
      }

      await tester.tap(find.byTooltip('联测组'));
      await waitFor(find.text('ns-a/api'));

      // Unbind member ws-b -> cancel first, then confirm.
      await tester.tap(find.widgetWithText(TextButton, '解绑').last);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
            .autofocus,
        isTrue,
      );
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(find.text('ns-b/worker'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '解绑').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认解绑'));
      await tester.runAsync(() async {
        for (
          var i = 0;
          i < 150 && find.text('ns-b/worker').evaluate().isNotEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 17));
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('ns-b/worker'), findsNothing);
      expect(find.text('ns-a/api'), findsOneWidget);

      // Delete group -> confirm, falls back cleanly to remaining group.
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
            .autofocus,
        isTrue,
      );
      await tester.tap(find.text('确认删除'));
      await waitFor(find.text('team-beta'));
      expect(find.text('team-alpha'), findsNothing);

      // External deletion of remaining selected group does not crash DropdownButton.
      await tester.runAsync(() => service.deleteJointTest('team-beta'));
      await tester.tap(find.byTooltip('刷新联测状态'));
      await waitFor(find.text('暂无联测组'));
      expect(tester.takeException(), isNull);
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_joint_test.dart';
import 'package:ghost_container_manager/services/kubernetes_test_run.dart';
import 'package:ghost_container_manager/services/project_service.dart';

import 'project_service_test.dart' show FakeProjectCli;

void main() {
  test('启动与刷新阶段及失败可重启恢复', () async {
    final root = await Directory.systemTemp.createTemp('gcm-stages-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);
    const op = 'start';
    final id = 'a' * 64;
    await registry.createIntent(
      operationId: op,
      directory: work.path,
      businessName: 'business',
      runtimeName: 'runtime',
      shouldStart: true,
    );
    await registry.recordIntentFailure(op, CreationFailureStage.create);
    expect(
      (await DirectoryRegistry(storage).readIntent(op))!.failureStage,
      CreationFailureStage.create,
    );
    await registry.advanceIntent(op, CreationPhase.created, containerId: id);
    await registry.recordIntentFailure(op, CreationFailureStage.register);
    await registry.advanceIntent(op, CreationPhase.registered, containerId: id);
    await registry.recordIntentFailure(op, CreationFailureStage.start);
    final restarted = DirectoryRegistry(storage);
    final pending = (await restarted.pendingIntents()).single;
    expect(pending.shouldStart, isTrue);
    expect(pending.containerId, id);
    expect(pending.failureStage, CreationFailureStage.start);
    expect(await restarted.query(work.path), ['container:$id']);
    await expectLater(
      restarted.advanceIntent(op, CreationPhase.completed, containerId: id),
      throwsStateError,
    );
    await restarted.advanceIntent(op, CreationPhase.started, containerId: id);
    await restarted.recordIntentFailure(op, CreationFailureStage.refresh);
    expect(
      (await DirectoryRegistry(storage).pendingIntents()).single.failureStage,
      CreationFailureStage.refresh,
    );
    await restarted.advanceIntent(op, CreationPhase.completed, containerId: id);
    expect(await restarted.pendingIntents(), isEmpty);
    expect((await restarted.readIntent(op))!.failureStage, isNull);
  });

  test('并发重复失败记录与推进不丢失已知容器', () async {
    final root = await Directory.systemTemp.createTemp('gcm-stage-race-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);
    final id = 'c' * 64;
    await registry.createIntent(
      operationId: 'op',
      directory: work.path,
      businessName: 'b',
      runtimeName: 'r',
      shouldStart: false,
    );
    await Future.wait(
      List.generate(
        8,
        (_) =>
            DirectoryRegistry(storage)
                .advanceIntent('op', CreationPhase.created, containerId: id),
      ),
    );
    await Future.wait(
      List.generate(
        8,
        (_) =>
            DirectoryRegistry(storage)
                .recordIntentFailure('op', CreationFailureStage.register),
      ),
    );
    await Future.wait(
      List.generate(
        8,
        (_) =>
            DirectoryRegistry(storage)
                .advanceIntent('op', CreationPhase.registered, containerId: id),
      ),
    );
    final recovered = (await DirectoryRegistry(
      storage,
    ).pendingIntents()).single;
    expect(recovered.containerId, id);
    expect(recovered.failureStage, isNull);
    expect(await registry.query(work.path), ['container:$id']);
  });

  test('旧已登记意图启动要求未知并保守保留', () async {
    final root = await Directory.systemTemp.createTemp('gcm-old-intent-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final path = await work.resolveSymbolicLinks();
    final id = 'b' * 64;
    final storage = File('${root.path}/registry.json');
    final interruptedId = 'c' * 64;
    final original =
        '{"version":1,"entries":{"$path":["container:$id"]},'
        '"intents":{"old":{"operationId":"old","directory":"$path","businessName":"b","runtimeName":"r","phase":"registered","containerId":"$id"},'
        '"interrupted":{"operationId":"interrupted","directory":"$path","businessName":"b","runtimeName":"r","phase":"created","shouldStart":false,"containerId":"$interruptedId"}}}';
    await storage.writeAsString(original);
    final registry = DirectoryRegistry(storage);
    expect((await registry.readIntent('old'))!.shouldStart, isNull);
    await expectLater(
      registry.advanceIntent('old', CreationPhase.completed, containerId: id),
      throwsStateError,
    );
    await expectLater(
      registry.advanceIntent(
        'interrupted',
        CreationPhase.registered,
        containerId: interruptedId,
      ),
      throwsA(isA<GcmException>()),
    );
    expect(await registry.query(work.path), isEmpty);
    expect(await registry.containerOwners(), {id: path});
    expect(await storage.readAsString(), original);
  });
  test('重启发现待恢复意图并识别大小写不同的容器归属', () async {
    final root = await Directory.systemTemp.createTemp('gcm-discover-');
    addTearDown(() => root.delete(recursive: true));
    final a = await Directory('${root.path}/a').create();
    final b = await Directory('${root.path}/b').create();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);
    await registry.createIntent(
      operationId: 'z',
      directory: a.path,
      businessName: 'one',
      runtimeName: 'runtime-one',
    );
    await registry.createIntent(
      operationId: 'a',
      directory: a.path,
      businessName: 'two',
      runtimeName: 'runtime-two',
    );
    final id = 'a' * 64;
    await registry.register(a.path, 'CONTAINER:${id.toUpperCase()}');
    await expectLater(registry.registerContainer(b.path, id), throwsStateError);
    expect(
      () => registry.registerContainer(b.path, 'short'),
      throwsArgumentError,
    );
    final restarted = DirectoryRegistry(storage);
    expect(
      (await restarted.pendingIntents()).map((intent) => intent.operationId),
      ['a', 'z'],
    );
    await restarted.advanceIntent('a', CreationPhase.created, containerId: id);
    await restarted.advanceIntent(
      'a',
      CreationPhase.registered,
      containerId: id,
    );
    expect(
      (await DirectoryRegistry(
        storage,
      ).pendingIntents()).map((intent) => intent.operationId),
      ['a', 'z'],
    );
    await restarted.advanceIntent(
      'a',
      CreationPhase.completed,
      containerId: id,
    );
    expect((await restarted.pendingIntents()).map((i) => i.operationId), ['z']);
  });
  test('跨 isolate 恢复锁互斥', () async {
    final root = await Directory.systemTemp.createTemp('gcm-isolate-lock-');
    addTearDown(() => root.delete(recursive: true));
    final storage = '${root.path}/registry.json';
    final workPath = root.path;
    final counter = '${root.path}/counter';
    await File(counter).writeAsString('0');
    await Future.wait(
      List.generate(
        8,
        (worker) => Isolate.run(() async {
          final registry = DirectoryRegistry(File(storage));
          for (var i = 0; i < 20; i++) {
            await registry.withIntentLock('shared', () async {
              final file = File(counter);
              final previous = int.parse(await file.readAsString());
              await Future<void>.delayed(const Duration(milliseconds: 2));
              await file.writeAsString('${previous + 1}');
            });
            await registry.register(workPath, 'container:worker-$worker-$i');
          }
        }),
      ),
    );
    expect(await File(counter).readAsString(), '160');
    expect(
      await DirectoryRegistry(File(storage)).query(workPath),
      hasLength(160),
    );
  });
  test('跨进程恢复锁互斥', () async {
    final root = await Directory.systemTemp.createTemp('gcm-process-lock-');
    addTearDown(() => root.delete(recursive: true));
    var sdk = Platform.environment['GCM_FLUTTER_SDK'];
    if (sdk == null) {
      var directory = File(Platform.resolvedExecutable).parent;
      while (directory.parent.path != directory.path) {
        if (await File('${directory.path}/bin/dart').exists()) {
          sdk = directory.path;
          break;
        }
        directory = directory.parent;
      }
    }
    expect(sdk, isNotNull, reason: 'Flutter SDK must be discoverable');
    final args = [
      'run',
      'test/support/directory_registry_process.dart',
      '${root.path}/registry.json',
      '${root.path}/marker',
    ];
    final processes = await Future.wait(
      List.generate(4, (_) => Process.start('$sdk/bin/dart', args)),
    );
    for (final process in processes) {
      final errors = process.stderr.transform(systemEncoding.decoder).join();
      final status = await process.exitCode;
      expect(status, 0, reason: await errors);
    }
  });

  test('持久化写入失败保留已提交意图', () async {
    final root = await Directory.systemTemp.createTemp('gcm-write-failure-');
    addTearDown(() async {
      await Process.run('chmod', ['700', root.path]);
      await root.delete(recursive: true);
    });
    final work = await Directory('${root.path}/work').create();
    final registry = DirectoryRegistry(File('${root.path}/registry.json'));
    await registry.createIntent(
      operationId: 'op',
      directory: work.path,
      businessName: 'business',
      runtimeName: 'runtime',
    );
    expect((await Process.run('chmod', ['500', root.path])).exitCode, 0);
    await expectLater(
      registry.advanceIntent(
        'op',
        CreationPhase.created,
        containerId: 'a' * 64,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect((await registry.readIntent('op'))?.phase, CreationPhase.prepared);
  });
  test('创建意图重启恢复、幂等推进及唯一容器归属', () async {
    final root = await Directory.systemTemp.createTemp('gcm-intent-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final other = await Directory('${root.path}/other').create();
    final alias = await Link('${root.path}/alias').create(work.path);
    final storage = File('${root.path}/registry.json');
    final id = 'a' * 64;
    final first = DirectoryRegistry(storage);
    final intent = await first.createIntent(
      operationId: 'op-1',
      directory: alias.path,
      businessName: 'business',
      runtimeName: 'runtime',
    );
    expect(intent.directory, await work.resolveSymbolicLinks());
    expect(intent.phase, CreationPhase.prepared);
    final restarted = DirectoryRegistry(storage);
    expect((await restarted.readIntent('op-1'))?.runtimeName, 'runtime');
    await restarted.advanceIntent(
      'op-1',
      CreationPhase.created,
      containerId: id,
    );
    await restarted.advanceIntent(
      'op-1',
      CreationPhase.registered,
      containerId: id,
    );
    await restarted.advanceIntent(
      'op-1',
      CreationPhase.registered,
      containerId: id,
    );
    expect(await restarted.query(work.path), ['container:$id']);
    await expectLater(
      restarted.register(other.path, 'container:$id'),
      throwsStateError,
    );
    await expectLater(
      restarted.advanceIntent(
        'op-1',
        CreationPhase.registered,
        containerId: 'b' * 64,
      ),
      throwsStateError,
    );
    await expectLater(
      restarted.createIntent(
        operationId: 'op-1',
        directory: other.path,
        businessName: 'business',
        runtimeName: 'runtime',
      ),
      throwsStateError,
    );
  });

  test('并发恢复和冲突登记序列化', () async {
    final root = await Directory.systemTemp.createTemp('gcm-intent-lock-');
    addTearDown(() => root.delete(recursive: true));
    final a = await Directory('${root.path}/a').create();
    final b = await Directory('${root.path}/b').create();
    final storage = File('${root.path}/registry.json');
    final first = DirectoryRegistry(storage);
    final second = DirectoryRegistry(storage);
    var running = 0;
    var maximum = 0;
    await Future.wait(
      List.generate(
        10,
        (index) =>
            (index.isEven ? first : second).withIntentLock('op', () async {
              running++;
              if (running > maximum) maximum = running;
              await Future<void>.delayed(const Duration(milliseconds: 2));
              running--;
            }),
      ),
    );
    expect(maximum, 1);
    final id = 'f' * 64;
    final results = await Future.wait(
      [a, b].map((directory) async {
        try {
          await DirectoryRegistry(storage)
              .register(directory.path, 'container:$id');
          return true;
        } on StateError {
          return false;
        }
      }),
    );
    expect(results.where((success) => success).length, 1);
  });

  test('损坏、错误类型及写入失败不会视为成功或空记录', () async {
    final root = await Directory.systemTemp.createTemp('gcm-intent-error-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);
    await storage.writeAsString('{broken');
    await expectLater(registry.query(work.path), throwsFormatException);
    await expectLater(
      registry.createIntent(
        operationId: 'op',
        directory: work.path,
        businessName: 'business',
        runtimeName: 'runtime',
      ),
      throwsFormatException,
    );
    expect(await storage.readAsString(), '{broken');
    await storage.delete();
    await Directory(storage.path).create();
    await expectLater(
      registry.query(work.path),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      registry.register(work.path, 'container:one'),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('新登记不会为旧格式的同路径记录补写身份', () async {
    final root = await Directory.systemTemp.createTemp('gcm-intent-legacy-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final path = await work.resolveSymbolicLinks();
    final oldId = 'a' * 64;
    final newId = 'b' * 64;
    await storage.writeAsString('{"$path":["container:$oldId"]}');
    final registry = DirectoryRegistry(storage);
    await registry.createIntent(
      operationId: 'legacy',
      directory: work.path,
      businessName: 'business',
      runtimeName: 'runtime',
    );
    await registry.registerContainer(path, newId);
    final reopened = DirectoryRegistry(storage);
    expect(await reopened.query(path), ['container:$newId']);
    expect(await reopened.containerOwners(), {oldId: path, newId: path});
    expect(
      await reopened.cleanupDirectoryStatus(
        path,
        await reopened.directoryIdentity(path),
      ),
      'identityUnverified',
    );
  });
  test('共享管理入口登记后在重建入口中可查询', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final directory = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    ProjectService createService() => ProjectService(
      cli: FakeProjectCli(),
      containerService: containers,
      imageService: ImageService(bridge: bridge),
      directoryRegistry: DirectoryRegistry(storage),
    );
    final first = createService();
    expect(await first.directoryRegistry.query(directory.path), isEmpty);
    expect(await storage.exists(), isFalse);
    await first.directoryRegistry.register(directory.path, 'container:one');
    expect(await createService().directoryRegistry.query(directory.path), [
      'container:one',
    ]);
  });
  test('查询未登记管理目录为空且不创建登记', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final directory = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/data/registry.json');
    final registry = DirectoryRegistry(storage);

    expect(await registry.query(directory.path), isEmpty);
    expect(await storage.exists(), isFalse);
  });

  test('显式登记关系在服务重建后持久可查询', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final directory = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/data/registry.json');
    await DirectoryRegistry(storage).register(directory.path, 'container:one');

    expect(await DirectoryRegistry(storage).query(directory.path), [
      'container:one',
    ]);
  });

  test('符号链接归一而父子管理目录相互隔离', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final parent = await Directory('${root.path}/parent').create();
    final child = await Directory('${parent.path}/child').create();
    final alias = await Link('${root.path}/alias').create(parent.path);
    final bridge = FakeContainerBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final service = ProjectService(
      cli: FakeProjectCli(),
      containerService: containers,
      imageService: ImageService(bridge: bridge),
      directoryRegistry: DirectoryRegistry(File('${root.path}/registry.json')),
    );
    final registry = service.directoryRegistry;
    await registry.register(alias.path, 'container:parent');
    await registry.register(child.path, 'container:child');
    expect(await registry.query(parent.path), ['container:parent']);
    expect(await registry.query('${alias.path}/child'), ['container:child']);
  });

  test('只接受本地现存绝对目录', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final file = await File('${root.path}/file').writeAsString('x');
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);
    for (final path in [
      'relative/path',
      'https://example.com/path',
      file.path,
      '${root.path}/missing',
    ]) {
      await expectLater(registry.query(path), throwsArgumentError);
      await expectLater(
        registry.register(path, 'container:one'),
        throwsArgumentError,
      );
    }
    expect(await storage.exists(), isFalse);
  });

  test('并发登记不会丢失关系', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    await Future.wait([
      DirectoryRegistry(storage).register(work.path, 'container:one'),
      DirectoryRegistry(storage).register(work.path, 'container:two'),
    ]);
    expect(
      await DirectoryRegistry(storage).query(work.path),
      unorderedEquals(['container:one', 'container:two']),
    );
  });

  test('管理目录搬迁不会迁移登记关系', () async {
    final root = await Directory.systemTemp.createTemp('gcm-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final original = await Directory('${root.path}/original').create();
    final registry = DirectoryRegistry(File('${root.path}/registry.json'));
    await registry.register(original.path, 'container:one');
    final moved = await original.rename('${root.path}/moved');
    expect(await registry.query(moved.path), isEmpty);
  });

  test('联合测试成员移除、组删除与过期 K8s 命名空间注销', () async {
    final root = await Directory.systemTemp.createTemp('gcm-k8s-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final dirA = await Directory('${root.path}/a').create();
    final dirB = await Directory('${root.path}/b').create();
    final pathA = await dirA.resolveSymbolicLinks();
    final pathB = await dirB.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('${root.path}/registry.json'));

    await registry.registerKubernetesNamespace(pathA, 't1', 'uid-a');
    await registry.registerKubernetesNamespace(pathB, 't1', 'uid-b');
    await registry.bindKubernetesJointTestMember(
      'grp',
      't1',
      JointTestMember(
        namespace: 'ns-a',
        service: 'svc-a',
        ownership: JointTestOwnership.workspace,
        directory: pathA,
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'grp',
      't1',
      JointTestMember(
        namespace: 'ns-b',
        service: 'svc-b',
        ownership: JointTestOwnership.workspace,
        directory: pathB,
      ),
    );

    expect(
      await registry.removeJointTestMember(group: 'grp', directory: pathA),
      isTrue,
    );
    expect(
      await registry.removeJointTestMember(group: 'grp', directory: pathA),
      isFalse,
    );
    final group = await registry.kubernetesJointTestGroup('grp');
    expect(group?.members.single.directory, pathB);

    expect(await registry.deleteJointTestGroup('grp'), isTrue);
    expect(await registry.deleteJointTestGroup('grp'), isFalse);
    expect(await registry.kubernetesJointTestGroup('grp'), isNull);

    expect(
      await registry.unregisterStaleKubernetesNamespace(
        pathA,
        targetId: 't1',
        namespaceUid: 'uid-a',
      ),
      isTrue,
    );
    expect(await registry.kubernetesNamespaceOwner('t1', 'uid-a'), isNull);
    expect(await registry.kubernetesNamespaceOwner('t1', 'uid-b'), pathB);
  });

  test('gone testRuns 按工作区上限 50 条裁剪最旧记录', () async {
    final root = await Directory.systemTemp.createTemp('gcm-testruns-cap-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final workPath = await work.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('${root.path}/registry.json'));

    await registry.registerKubernetesNamespace(workPath, 't1', 'uid-1');
    String hexId(int i) => i.toRadixString(16).padLeft(32, '0');
    for (var i = 0; i < 55; i++) {
      final runId = hexId(i);
      await registry.reserveKubernetesTestRun(
        KubernetesTestRun(
          id: runId,
          workspace: workPath,
          targetId: 't1',
          namespace: 'ns',
          namespaceUid: 'uid-1',
          jobName: 'gcm-test-$runId',
        ),
      );
      await registry.recordKubernetesTestSubmission(
        runId,
        cleanup: KubernetesTestCleanup.gone,
      );
    }

    final runs = await registry.kubernetesTestRuns(
      workPath,
      includeHistory: true,
    );
    final goneIds = runs
        .where((r) => r.cleanup == KubernetesTestCleanup.gone)
        .map((r) => r.id)
        .toList();
    expect(goneIds.length, 50);
    expect(goneIds, isNot(contains(hexId(0))));
    expect(goneIds, isNot(contains(hexId(4))));
    expect(goneIds, contains(hexId(5)));
    expect(goneIds, contains(hexId(54)));
  });

  test('缓存命中与外部损坏 JSON 保护（不静默清空）', () async {
    final root = await Directory.systemTemp.createTemp('gcm-cache-corrupt-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);

    await registry.register(work.path, 'container:one');
    // Cached read
    expect(await registry.query(work.path), ['container:one']);

    // External corrupt write should invalidate cache and throw FormatException
    // without wiping the file.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await storage.writeAsString('{corrupt json');
    await expectLater(
      registry.query(work.path),
      throwsA(isA<FormatException>()),
    );
    expect(await storage.readAsString(), '{corrupt json');
  });

  test(
    'unregisterDirectory removes metadata only and preserves invariants',
    () async {
      final root = await Directory.systemTemp.createTemp('gcm-unreg-');
      addTearDown(() => root.delete(recursive: true));
      final workA = await Directory('${root.path}/a').create();
      final marker = File('${workA.path}/keep-me.txt');
      await marker.writeAsString('important');
      final workB = await Directory('${root.path}/b').create();
      final pathA = await workA.resolveSymbolicLinks();
      final pathB = await workB.resolveSymbolicLinks();
      final storage = File('${root.path}/registry.json');
      final registry = DirectoryRegistry(storage);

      final containerId = 'a' * 64;
      await registry.registerRetainedContainer(
        pathA,
        containerId,
        'gcm-task-${'0' * 32}',
      );
      await registry.registerKubernetesNamespace(pathA, 't1', 'uid-a');
      await registry.reserveKubernetesTestRun(
        KubernetesTestRun(
          id: '1' * 32,
          workspace: pathA,
          targetId: 't1',
          namespace: 'ns-a',
          namespaceUid: 'uid-a',
          jobName: 'gcm-test-${'1' * 32}',
        ),
      );
      await registry.createIntent(
        operationId: 'done-op',
        directory: pathA,
        businessName: 'web',
        runtimeName: 'web',
      );
      final intentContainer = 'b' * 64;
      await registry.advanceIntent(
        'done-op',
        CreationPhase.created,
        containerId: intentContainer,
      );
      await registry.advanceIntent(
        'done-op',
        CreationPhase.registered,
        containerId: intentContainer,
      );
      await registry.advanceIntent(
        'done-op',
        CreationPhase.completed,
        containerId: intentContainer,
      );

      await registry.register(pathB, 'container:${'c' * 64}');

      // Active test run blocks unregisterDirectory until finished.
      await expectLater(
        registry.unregisterDirectory(pathA),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
      await registry.recordKubernetesTestSubmission('1' * 32, finished: true);

      expect(await registry.unregisterDirectory(pathA), isTrue);
      expect(await registry.unregisterDirectory(pathA), isFalse);
      expect(await marker.exists(), isTrue);
      expect(await marker.readAsString(), 'important');

      // Fresh reader confirms registry JSON invariants remain valid.
      final reloaded = DirectoryRegistry(storage);
      expect(await reloaded.registeredDirectories(), [pathB]);
      expect(await reloaded.kubernetesNamespaceOwner('t1', 'uid-a'), isNull);
      expect(await reloaded.containerOwners(), {'c' * 64: pathB});

      // Missing (deleted) directory can still be unregistered.
      await workB.delete(recursive: true);
      expect(await reloaded.unregisterDirectory(pathB), isTrue);
      expect(await reloaded.registeredDirectories(), isEmpty);

      // Unfinished intent blocks unregisterDirectory.
      final workC = await Directory('${root.path}/c').create();
      final pathC = await workC.resolveSymbolicLinks();
      await reloaded.createIntent(
        operationId: 'pending-op',
        directory: pathC,
        businessName: 'job',
        runtimeName: 'job',
      );
      await expectLater(
        reloaded.unregisterDirectory(pathC),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );

      await expectLater(
        reloaded.unregisterDirectory('relative/dir'),
        throwsArgumentError,
      );
    },
  );

  test(
    'P0-4: KubernetesServiceOwnership.fromJson supports all 10 manifest kinds',
    () {
      for (final kind in const [
        'Deployment',
        'Service',
        'ConfigMap',
        'Secret',
        'PersistentVolumeClaim',
        'Ingress',
        'StatefulSet',
        'DaemonSet',
        'CronJob',
        'HorizontalPodAutoscaler',
      ]) {
        final record = KubernetesServiceOwnership(
          targetId: 't1',
          namespaceUid: 'ns-uid',
          kind: kind,
          name: 'item',
          uid: 'uid-$kind',
          files: const ['/workspace/manifest.yaml'],
        );
        final decoded = KubernetesServiceOwnership.fromJson(record.toJson());
        expect(decoded.kind, kind);
        expect(decoded.uid, 'uid-$kind');
      }
      for (final badKind in const ['ClusterRole', 'Pod', 'Node', '']) {
        expect(
          () => KubernetesServiceOwnership.fromJson({
            'targetId': 't1',
            'namespaceUid': 'ns-uid',
            'kind': badKind,
            'name': 'item',
            'uid': 'uid-1',
            'files': ['/workspace/manifest.yaml'],
          }),
          throwsFormatException,
        );
      }
    },
  );

  test('P0-5: unregisterStaleKubernetesNamespace blocks active testRuns and cleans testRuns, services, and jointTests', () async {
    final root = await Directory.systemTemp.createTemp('gcm-p05-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final other = await Directory('${root.path}/other').create();
    final workPath = await work.resolveSymbolicLinks();
    final otherPath = await other.resolveSymbolicLinks();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);

    await registry.registerKubernetesNamespace(workPath, 't1', 'uid-stale');
    await registry.registerKubernetesNamespace(otherPath, 't1', 'uid-keep');
    await registry.registerKubernetesServiceOwnership(
      workPath,
      KubernetesServiceOwnership(
        targetId: 't1',
        namespaceUid: 'uid-stale',
        kind: 'ConfigMap',
        name: 'cfg',
        uid: 'cm-uid',
        files: ['$workPath/cm.yaml'],
      ),
    );
    await registry.registerKubernetesServiceOwnership(
      otherPath,
      KubernetesServiceOwnership(
        targetId: 't1',
        namespaceUid: 'uid-keep',
        kind: 'Service',
        name: 'svc',
        uid: 'svc-uid',
        files: ['$otherPath/svc.yaml'],
      ),
    );
    const runId = 'a1b2c3d4e5f60718293a4b5c6d7e8f90';
    await registry.reserveKubernetesTestRun(
      KubernetesTestRun(
        id: runId,
        workspace: workPath,
        targetId: 't1',
        namespace: 'ns-stale',
        namespaceUid: 'uid-stale',
        jobName: 'gcm-test-$runId',
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'solo-group',
      't1',
      JointTestMember(
        namespace: 'ns-stale',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: workPath,
        namespaceUid: 'uid-stale',
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'shared-group',
      't1',
      JointTestMember(
        namespace: 'ns-stale',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: workPath,
        namespaceUid: 'uid-stale',
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'shared-group',
      't1',
      JointTestMember(
        namespace: 'ns-keep',
        service: 'db',
        ownership: JointTestOwnership.workspace,
        directory: otherPath,
        namespaceUid: 'uid-keep',
      ),
    );

    // Active test run must block without modifying the registry.
    await expectLater(
      registry.unregisterStaleKubernetesNamespace(
        workPath,
        targetId: 't1',
        namespaceUid: 'uid-stale',
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
    expect(
      await registry.kubernetesNamespaceOwner('t1', 'uid-stale'),
      workPath,
    );

    await registry.recordKubernetesTestSubmission(runId, finished: true);
    expect(
      await registry.unregisterStaleKubernetesNamespace(
        workPath,
        targetId: 't1',
        namespaceUid: 'uid-stale',
      ),
      isTrue,
    );

    // Fresh instance (bypassing cache) reads and writes cleanly.
    final fresh = DirectoryRegistry(storage);
    expect(await fresh.kubernetesNamespaceOwner('t1', 'uid-stale'), isNull);
    expect(
      await fresh.kubernetesTestRuns(workPath, includeHistory: true),
      isEmpty,
    );
    expect(await fresh.kubernetesServiceOwnerships(workPath), isEmpty);
    expect(await fresh.kubernetesJointTestGroup('solo-group'), isNull);
    final shared = await fresh.kubernetesJointTestGroup('shared-group');
    expect(shared?.members.single.namespaceUid, 'uid-keep');
    expect(await fresh.kubernetesNamespaceOwner('t1', 'uid-keep'), otherPath);
    expect(await fresh.kubernetesServiceOwnerships(otherPath), hasLength(1));
    await fresh.register(otherPath, 'container:post-check');
    expect(await fresh.query(otherPath), ['container:post-check']);
  });

  test('P1-3: unregisterDirectory forceUnverifiedLegacy clears legacy unverified intents only', () async {
    final root = await Directory.systemTemp.createTemp('gcm-p13-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final path = await work.resolveSymbolicLinks();
    final storage = File('${root.path}/registry.json');
    final cid = 'd' * 64;
    final legacyJson = jsonEncode({
      'version': 1,
      'entries': {
        path: ['container:$cid'],
      },
      'intents': {
        'legacy-op': {
          'operationId': 'legacy-op',
          'directory': path,
          'businessName': 'b',
          'runtimeName': 'r',
          'phase': 'created',
          'shouldStart': false,
          'containerId': cid,
        },
      },
    });
    await storage.writeAsString(legacyJson);
    final registry = DirectoryRegistry(storage);

    // Blocked by default and file stays unmodified (no auto-backfill).
    await expectLater(
      registry.unregisterDirectory(path),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
    expect(await storage.readAsString(), legacyJson);

    // Adding a verified incomplete intent keeps forceUnverifiedLegacy blocked.
    await registry.createIntent(
      operationId: 'verified-op',
      directory: path,
      businessName: 'v',
      runtimeName: 'v',
    );
    await expectLater(
      registry.unregisterDirectory(path, forceUnverifiedLegacy: true),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Reset to legacy-only unverified intent and clear with opt-in flag.
    await storage.writeAsString(legacyJson);
    final fresh = DirectoryRegistry(storage);
    expect(
      await fresh.unregisterDirectory(path, forceUnverifiedLegacy: true),
      isTrue,
    );
    expect(await DirectoryRegistry(storage).registeredDirectories(), isEmpty);
    expect(await DirectoryRegistry(storage).pendingIntents(), isEmpty);
  });

  test('P1-12: failed policy write preserves cache, schema error clears cache, and corrupt types throw FormatException', () async {
    final root = await Directory.systemTemp.createTemp('gcm-p112-cache-');
    addTearDown(() async {
      await Process.run('chmod', ['700', root.path]);
      await root.delete(recursive: true);
    });
    final work = await Directory('${root.path}/work').create();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);

    await registry.setCleanupPolicy(
      work.path,
      workspacePreauthorization: false,
      longTermRetention: false,
    );
    expect(
      (await registry.cleanupPolicy(work.path)).workspacePreauthorization,
      isFalse,
    );

    // Force _write to fail after mutating cloned _StoredCleanupPolicy.
    expect((await Process.run('chmod', ['500', root.path])).exitCode, 0);
    await expectLater(
      registry.setCleanupPolicy(
        work.path,
        workspacePreauthorization: true,
        longTermRetention: true,
      ),
      throwsA(isA<FileSystemException>()),
    );
    // Cached read must still reflect persisted policy.
    final policy = await registry.cleanupPolicy(work.path);
    expect(policy.workspacePreauthorization, isFalse);
    expect(policy.longTermRetention, isFalse);
    expect((await Process.run('chmod', ['700', root.path])).exitCode, 0);

    // Schema validation errors throw FormatException (never TypeError) and clear cache.
    final validCid = 'e' * 64;
    for (final corrupt in <Map<String, Object?>>[
      {
        'version': 1,
        'entries': <String, Object?>{},
        'intents': <String, Object?>{},
        'composeSources': {
          validCid: {
            'project': 'demo',
            'files': [123],
            'envFiles': <String>[],
          },
        },
      },
      {
        'version': 1,
        'entries': <String, Object?>{},
        'intents': <String, Object?>{},
        'composeSources': {
          validCid: {
            'project': 'demo',
            'files': <String>[],
            'envFiles': [false],
          },
        },
      },
      {
        'version': 1,
        'entries': <String, Object?>{},
        'intents': <String, Object?>{},
        'retainedCleanup': {
          'plan:$validCid': {
            'planId': 'plan',
            'path': '/work',
            'id': validCid,
            'reference': 'gcm-task-${'0' * 32}',
            'source': 'manual',
            'time': '2026-12-01T00:00:00Z',
            'status': 'deleted',
            'reason': 'ok',
            'directoryIdentity': 42,
          },
        },
      },
      {
        'version': 1,
        'entries': <String, Object?>{},
        'intents': <String, Object?>{},
        'retainedCleanup': {
          'plan:$validCid': {
            'planId': 'plan',
            'path': '/work',
            'id': validCid,
            'reference': 'gcm-task-${'0' * 32}',
            'source': 'manual',
            'time': '2026-12-01T00:00:00Z',
            'status': 'deleted',
            'reason': 'ok',
            'workspaceVolumes': ['not-a-map'],
          },
        },
      },
      {
        'version': 1,
        'entries': <String, Object?>{},
        'intents': <String, Object?>{},
        'retainedCleanup': {
          'plan:$validCid': {
            'planId': 'plan',
            'path': '/work',
            'id': validCid,
            'reference': 'gcm-task-${'0' * 32}',
            'source': 'manual',
            'time': '2026-12-01T00:00:00Z',
            'status': 'deleted',
            'reason': 'ok',
            'volumeTarget': 'not-a-map',
          },
        },
      },
      {
        'version': 1,
        'entries': <String, Object?>{},
        'intents': <String, Object?>{},
        'retainedCleanup': {
          'plan:$validCid': {
            'planId': 'plan',
            'path': '/work',
            'id': validCid,
            'reference': 'gcm-task-${'0' * 32}',
            'source': 'unknown-source',
            'time': '2026-12-01T00:00:00Z',
            'status': 'deleted',
            'reason': 'ok',
          },
        },
      },
    ]) {
      final raw = jsonEncode(corrupt);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await storage.writeAsString(raw);
      await expectLater(registry.query(work.path), throwsFormatException);
      // Corrupt file must never be wiped or rewritten.
      expect(await storage.readAsString(), raw);
    }
  });

  test('P1-12: unregisterDirectory cleans compose-source, blocks pending retainedCleanup, cleans finished cleanup/jointTests, and resolves deleted symlink ancestor', () async {
    final root = await Directory.systemTemp.createTemp('gcm-p112-unreg-');
    addTearDown(() => root.delete(recursive: true));
    final realParent = await Directory('${root.path}/real').create();
    final alias = await Link('${root.path}/alias').create(realParent.path);
    final work = await Directory('${realParent.path}/work').create();
    final other = await Directory('${realParent.path}/other').create();
    final workPath = await work.resolveSymbolicLinks();
    final otherPath = await other.resolveSymbolicLinks();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);

    final cid = 'f' * 64;
    await registry.registerContainers(
      workPath,
      [cid],
      composeSources: {
        cid: ComposeProjectInput(
          projectName: 'demo',
          files: ['$workPath/compose.yaml'],
          envFiles: const [],
        ),
      },
    );
    await registry.bindKubernetesJointTestMember(
      'grp-drop',
      't1',
      JointTestMember(
        namespace: 'ns-w',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: workPath,
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'grp-keep',
      't1',
      JointTestMember(
        namespace: 'ns-w',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: workPath,
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'grp-keep',
      't1',
      JointTestMember(
        namespace: 'ns-o',
        service: 'db',
        ownership: JointTestOwnership.workspace,
        directory: otherPath,
      ),
    );

    // Reclaim container via workspace cleanup to turn container:<id> into compose-source:<id>
    // and leave a retainedCleanup record.
    final identity = (await registry.directoryIdentity(workPath))!;
    final pendingCid = '9' * 64;
    await registry.reclaimRetainedContainer(
      workPath,
      cid,
      planId: 'plan-done',
      reference: 'web',
      source: RetainedCleanupSource.manual,
      time: DateTime.utc(2026, 12, 1),
      expectedDirectoryIdentity: identity,
      workspaceKind: 'container',
      reclaim: (_, _, _) async =>
          (status: RetainedCleanupStatus.deleted, reason: 'absenceVerified'),
    );
    expect(await registry.composeSources(workPath), contains(cid));

    // Inject a submitted retainedCleanup record (blocks unregisterDirectory).
    final raw =
        jsonDecode(await storage.readAsString()) as Map<String, dynamic>;
    final cleanupMap = Map<String, dynamic>.from(raw['retainedCleanup'] as Map);
    cleanupMap['plan-sub:$pendingCid'] = {
      'planId': 'plan-sub',
      'path': workPath,
      'id': pendingCid,
      'reference': 'gcm-task-${'1' * 32}',
      'source': 'manual',
      'time': '2026-12-02T00:00:00Z',
      'status': 'submitted',
      'reason': 'eligible',
    };
    raw['retainedCleanup'] = cleanupMap;
    await storage.writeAsString(jsonEncode(raw));

    await expectLater(
      registry.unregisterDirectory(workPath),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Transition to pending -> still blocks.
    cleanupMap['plan-sub:$pendingCid']['status'] = 'pending';
    await storage.writeAsString(jsonEncode(raw));
    await expectLater(
      registry.unregisterDirectory(workPath),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Transition to failed -> allowed.
    cleanupMap['plan-sub:$pendingCid']['status'] = 'failed';
    await storage.writeAsString(jsonEncode(raw));

    // Delete directory on disk and unregister through the symlinked parent alias!
    await work.delete(recursive: true);
    expect(await registry.unregisterDirectory('${alias.path}/work'), isTrue);

    final fresh = DirectoryRegistry(storage);
    expect(await fresh.registeredDirectories(), isEmpty);
    expect(await fresh.retainedCleanupRecords(workPath), isEmpty);
    expect(await fresh.kubernetesJointTestGroup('grp-drop'), isNull);
    expect(
      (await fresh.kubernetesJointTestGroup('grp-keep'))
          ?.members
          .single
          .directory,
      otherPath,
    );
    final persisted =
        jsonDecode(await storage.readAsString()) as Map<String, dynamic>;
    expect(persisted.containsKey('composeSources'), isFalse);
    expect(persisted.containsKey('retainedCleanup'), isFalse);
  });

  test('unregisterDirectory blocks while K8s namespace, K8s workspace, or Compose locks are held and succeeds after release', () async {
    final root = await Directory.systemTemp.createTemp('gcm-unreg-locks-');
    addTearDown(() => root.delete(recursive: true));
    final work = await Directory('${root.path}/work').create();
    final workPath = await work.resolveSymbolicLinks();
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);

    final cid = '1' * 64;
    await registry.registerContainers(
      workPath,
      [cid],
      composeSources: {
        cid: ComposeProjectInput(
          projectName: 'busy-proj',
          files: ['$workPath/compose.yaml'],
          envFiles: const [],
        ),
      },
    );
    await registry.registerKubernetesNamespace(
      workPath,
      'cluster-1',
      'ns-uid-1',
      name: 'busy-ns',
    );
    // Reload to ensure persisted kubernetesNamespaceNames survives restart.
    final reloaded = DirectoryRegistry(storage);

    Future<void> expectConflict() => expectLater(
      reloaded.unregisterDirectory(workPath),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // 1. Kubernetes namespace lock (by name).
    final nsEntered = Completer<void>();
    final nsRelease = Completer<void>();
    final nsFuture = reloaded.withKubernetesNamespaceLock(
      'cluster-1',
      'busy-ns',
      () async {
        nsEntered.complete();
        await nsRelease.future;
      },
    );
    await nsEntered.future;
    await expectConflict();
    nsRelease.complete();
    await nsFuture;

    // 2. Kubernetes workspace lock.
    final wsEntered = Completer<void>();
    final wsRelease = Completer<void>();
    final wsFuture = reloaded.withKubernetesWorkspaceLock(workPath, () async {
      wsEntered.complete();
      await wsRelease.future;
    });
    await wsEntered.future;
    await expectConflict();
    wsRelease.complete();
    await wsFuture;

    // 3. Compose project lock.
    final composeEntered = Completer<void>();
    final composeRelease = Completer<void>();
    final composeFuture = reloaded.withComposeProjectLock(
      'busy-proj',
      () async {
        composeEntered.complete();
        await composeRelease.future;
      },
    );
    await composeEntered.future;
    await expectConflict();
    composeRelease.complete();
    await composeFuture;

    // 4. Cross-isolate flock on the Compose lock also blocks without deadlock.
    final ready = ReceivePort();
    final stop = ReceivePort();
    final iso = await Isolate.spawn(_holdComposeLock, (
      storage.path,
      'busy-proj',
      ready.sendPort,
    ));
    addTearDown(iso.kill);
    final stopSend = await ready.first as SendPort;
    ready.close();
    await expectConflict();
    stopSend.send(stop.sendPort);
    await stop.first;
    stop.close();

    // 5. Unrelated locks do not block, and unregisterDirectory succeeds once target locks are free.
    final otherEntered = Completer<void>();
    final otherRelease = Completer<void>();
    final otherFuture = reloaded.withComposeProjectLock('other-proj', () async {
      otherEntered.complete();
      await otherRelease.future;
    });
    await otherEntered.future;
    expect(await reloaded.unregisterDirectory(workPath), isTrue);
    otherRelease.complete();
    await otherFuture;

    final persisted =
        jsonDecode(await storage.readAsString()) as Map<String, dynamic>;
    expect(persisted.containsKey('kubernetesNamespaceNames'), isFalse);
  });
}

Future<void> _holdComposeLock((String, String, SendPort) message) async {
  final (storagePath, project, ready) = message;
  final registry = DirectoryRegistry(File(storagePath));
  final release = ReceivePort();
  await registry.withComposeProjectLock(project, () async {
    ready.send(release.sendPort);
    final ack = await release.first as SendPort;
    release.close();
    ack.send(true);
  });
}

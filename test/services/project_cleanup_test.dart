import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';

import 'container_service_test.dart' show snapshotPayload;
import 'project_service_test.dart' show addImage;

void main() {
  late Directory temp;
  late FakeContainerBridge bridge;
  late ContainerService containers;
  late ProjectCleanup cleanup;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('gcm-cleanup-');
    bridge = FakeContainerBridge();
    containers = ContainerService(bridge: bridge);
    cleanup = ProjectCleanup(
      directory: temp.path,
      containers: containers,
      images: ImageService(bridge: bridge, containerService: containers),
    );
  });

  tearDown(() async {
    await containers.dispose();
    await temp.delete(recursive: true);
  });

  test(
    'image deletion fails closed when the retention store is a file',
    () async {
      final store = File('${temp.path}/project-resources');
      await store.writeAsString('invalid store');
      const reference = 'demo-image:latest';
      addImage(bridge, reference);
      final images = ImageService(bridge: bridge, containerService: containers);
      ProjectCleanup(
        directory: store.path,
        containers: containers,
        images: images,
      );

      await expectLater(
        images.delete(reference),
        throwsA(
          isA<GcmException>().having(
            (error) => error.code,
            'code',
            GcmErrorCode.internal,
          ),
        ),
      );
      expect(bridge.calls, isNot(contains('imageDelete:$reference')));
    },
  );

  test('image deletion allows an initially absent retention store', () async {
    final store = Directory('${temp.path}/project-resources');
    const reference = 'demo-image:latest';
    addImage(bridge, reference);
    final images = ImageService(bridge: bridge, containerService: containers);
    ProjectCleanup(
      directory: store.path,
      containers: containers,
      images: images,
    );

    await images.delete(reference);
    expect(bridge.deletedImages, [reference]);
    expect(await store.exists(), isFalse);
  });

  Future<String> recordImage(
    String reference, {
    List<String> supersedes = const [],
    List<String> dependsOn = const [],
    bool keep = false,
  }) async {
    addImage(bridge, reference, project: 'demo');
    return (await cleanup.record(
          project: 'demo',
          kind: 'image',
          reference: reference,
          purpose: 'build',
          supersedes: supersedes,
          dependsOn: dependsOn,
          keep: keep,
        ))['id']
        as String;
  }

  Future<String> recordContainer(
    String id, {
    String state = 'stopped',
    bool resultsCollected = true,
  }) async {
    bridge.containers.add(
      snapshotPayload(
        id: id,
        status: state,
        labels: {'com.ghost233.project': 'demo'},
      ),
    );
    return (await cleanup.record(
          project: 'demo',
          kind: 'container',
          reference: id,
          purpose: 'test',
          temporary: true,
          resultsCollected: resultsCollected,
        ))['id']
        as String;
  }

  test(
    'relations persist across service restart; planning never deletes',
    () async {
      final old = await recordImage('demo-old:latest');
      await recordImage('demo-new:latest', supersedes: [old]);
      final restarted = ProjectCleanup(
        directory: temp.path,
        containers: containers,
        images: ImageService(bridge: bridge, containerService: containers),
      );
      expect(await restarted.resources('demo'), hasLength(2));
      final plan = await restarted.plan('demo');
      expect((plan['candidates'] as List).single['id'], old);
      expect(bridge.calls.where((c) => c.contains('Delete')), isEmpty);
    },
  );

  test(
    'only explicitly approved candidates are deleted; no stop or force',
    () async {
      final first = await recordContainer('test-one');
      final second = await recordContainer('test-two');
      final plan = await cleanup.plan('demo');
      final report = await cleanup.execute(
        project: 'demo',
        planId: plan['planId'] as String,
        approved: [first],
      );
      expect(report['deleted'], [first]);
      expect(bridge.calls, contains('containerDelete:test-one force=false'));
      expect(bridge.calls.any((c) => c.startsWith('containerStop')), isFalse);
      expect(bridge.containers, hasLength(1));
      expect((await cleanup.resources('demo')).single['id'], second);
      expect(
        () => cleanup.execute(
          project: 'demo',
          planId: plan['planId'] as String,
          approved: [second],
        ),
        throwsA(isA<GcmException>()),
      );
    },
  );

  test(
    'running, uncollected and unregistered resources are retained',
    () async {
      await recordContainer('running', state: 'running');
      await recordContainer('failed-test', resultsCollected: false);
      bridge.containers.add(
        snapshotPayload(id: 'unknown-old', status: 'stopped'),
      );
      final plan = await cleanup.plan('demo');
      expect(plan['candidates'], isEmpty);
      expect(plan['retained'], hasLength(2));
    },
  );

  test('container restarted after approval plan is skipped', () async {
    final id = await recordContainer('test');
    final plan = await cleanup.plan('demo');
    bridge.containers.single['status'] = 'running';
    final report = await cleanup.execute(
      project: 'demo',
      planId: plan['planId'] as String,
      approved: [id],
    );
    expect(report['deleted'], isEmpty);
    expect((report['skipped'] as List).single['reason'], 'running');
  });

  test('same name with new creation date is not deleted', () async {
    final id = await recordContainer('test');
    final plan = await cleanup.plan('demo');
    (bridge.containers.single['configuration'] as Map)['creationDate'] =
        '2026-10-30T12:00:00Z';
    final report = await cleanup.execute(
      project: 'demo',
      planId: plan['planId'] as String,
      approved: [id],
    );
    expect(report['deleted'], isEmpty);
    expect((report['skipped'] as List).single['reason'], 'identityChanged');
  });

  test(
    'retagged image and external container references are protected',
    () async {
      final old = await recordImage('demo-old:latest');
      await recordImage('demo-new:latest', supersedes: [old]);
      final plan = await cleanup.plan('demo');
      final inspected = bridge.imageInspectResponses['demo-old:latest']!;
      final originalId = inspected['digest'];
      inspected['digest'] = 'sha256:${'f' * 64}';
      final report = await cleanup.execute(
        project: 'demo',
        planId: plan['planId'] as String,
        approved: [old],
      );
      expect(report['deleted'], isEmpty);
      expect((report['skipped'] as List).single['reason'], 'identityChanged');
      inspected['digest'] = originalId;
      bridge.containers.add(
        snapshotPayload(
          id: 'external',
          image: 'demo-old:latest',
          status: 'stopped',
        ),
      );
      expect((await cleanup.plan('demo'))['candidates'], isEmpty);
    },
  );

  test('cross project dependency blocks cleanup and is rechecked', () async {
    final old = await recordImage('demo-old:latest');
    await recordImage('demo-new:latest', supersedes: [old]);
    final plan = await cleanup.plan('demo');
    addImage(bridge, 'other-api:latest', project: 'other');
    await cleanup.record(
      project: 'other',
      kind: 'image',
      reference: 'other-api:latest',
      purpose: 'build',
      dependsOn: [old],
    );
    final report = await cleanup.execute(
      project: 'demo',
      planId: plan['planId'] as String,
      approved: [old],
    );
    expect(report['deleted'], isEmpty);
    expect((report['skipped'] as List).single['reason'], 'dependency');
  });

  test('approved image delete reports runtime failure separately', () async {
    const reference = 'demo-old:latest';
    final old = await recordImage(reference);
    await recordImage('demo-new:latest', supersedes: [old]);
    final plan = await cleanup.plan('demo');
    bridge.imageDeleteFailures[reference] = 'permission denied';
    final report = await cleanup.execute(
      project: 'demo',
      planId: plan['planId'] as String,
      approved: [old],
    );
    expect(report['deleted'], isEmpty);
    expect(report['skipped'], isEmpty);
    expect((report['failed'] as List).single, containsPair('id', old));
    expect(
      (report['failed'] as List).single['error'],
      contains('PERMISSION_DENIED'),
    );
  });

  test(
    'late cross-project keep protects all aliases of an approved image',
    () async {
      const firstTag = 'frozen/runtime:22';
      const secondTag = 'scratch/runtime:22';
      final imageId = 'sha256:${'a' * 64}';
      final digest = 'frozen/runtime@sha256:${'b' * 64}';
      final images = ImageService(bridge: bridge, containerService: containers);
      cleanup = ProjectCleanup(containers: containers, images: images);
      for (final reference in [firstTag, secondTag]) {
        bridge.images.add({'reference': reference, 'digest': imageId});
      }
      for (final reference in [firstTag, secondTag, digest, imageId]) {
        bridge.imageInspectResponses[reference] = {
          'reference': reference,
          'digest': imageId,
        };
      }
      final candidate = await cleanup.record(
        project: 'scratch',
        kind: 'image',
        reference: secondTag,
        purpose: 'temporary build',
        temporary: true,
        resultsCollected: true,
      );
      final plan = await cleanup.plan('scratch');
      expect((plan['candidates'] as List).single['id'], candidate['id']);
      await cleanup.record(
        project: 'frozen',
        kind: 'image',
        reference: firstTag,
        purpose: 'frozen runtime',
        keep: true,
      );
      final report = await cleanup.execute(
        project: 'scratch',
        planId: plan['planId'] as String,
        approved: [candidate['id'] as String],
      );
      expect(report['deleted'], isEmpty);
      expect((report['skipped'] as List).single['reason'], 'keep');
      for (final reference in [firstTag, secondTag, digest, imageId]) {
        await expectLater(
          images.delete(reference),
          throwsA(
            isA<GcmException>().having(
              (error) => error.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
      }
      expect(bridge.deletedImages, isEmpty);
    },
  );

  test(
    'unknown approvals and wrong project are rejected before deletion',
    () async {
      await recordContainer('test');
      final plan = await cleanup.plan('demo');
      for (final project in ['demo', 'other']) {
        await expectLater(
          () => cleanup.execute(
            project: project,
            planId: plan['planId'] as String,
            approved: ['unknown'],
          ),
          throwsA(isA<GcmException>()),
        );
      }
      expect(bridge.calls.where((c) => c.contains('Delete')), isEmpty);
    },
  );

  test('keep and changed relationship invalidate previous approval', () async {
    final id = await recordContainer('test');
    final plan = await cleanup.plan('demo');
    await cleanup.record(
      project: 'demo',
      kind: 'container',
      reference: 'test',
      purpose: 'debug',
      temporary: true,
      resultsCollected: true,
      keep: true,
    );
    final report = await cleanup.execute(
      project: 'demo',
      planId: plan['planId'] as String,
      approved: [id],
    );
    expect(report['deleted'], isEmpty);
    expect(report['skipped'], isNotEmpty);
  });
  test('expired and replaced plans cannot authorize cleanup', () async {
    var now = DateTime.utc(2026, 10, 30);
    cleanup = ProjectCleanup(
      directory: temp.path,
      containers: containers,
      images: ImageService(bridge: bridge, containerService: containers),
      clock: () => now,
    );
    final id = await recordContainer('test');
    final first = await cleanup.plan('demo');
    final second = await cleanup.plan('demo');
    await expectLater(
      () => cleanup.execute(
        project: 'demo',
        planId: first['planId'] as String,
        approved: [id],
      ),
      throwsA(isA<GcmException>()),
    );
    now = now.add(const Duration(minutes: 31));
    await expectLater(
      () => cleanup.execute(
        project: 'demo',
        planId: second['planId'] as String,
        approved: [id],
      ),
      throwsA(isA<GcmException>()),
    );
    expect(bridge.deleteCalls, 0);
  });

  test(
    'delete failures remain recorded and other approved items proceed',
    () async {
      final first = await recordContainer('fail');
      final second = await recordContainer('ok');
      bridge.writeFailures['delete:fail'] = 'runtime failure';
      final plan = await cleanup.plan('demo');
      final report = await cleanup.execute(
        project: 'demo',
        planId: plan['planId'] as String,
        approved: [first, second],
      );
      expect(report['deleted'], [second]);
      expect((report['failed'] as List).single['id'], first);
      expect((await cleanup.resources('demo')).single['id'], first);
    },
  );

  test(
    'relationship cycles, conflicting owners and corrupt storage fail closed',
    () async {
      final first = await recordImage('demo-one:latest');
      final second = await recordImage('demo-two:latest', dependsOn: [first]);
      await expectLater(
        () => cleanup.record(
          project: 'demo',
          kind: 'image',
          reference: 'demo-one:latest',
          purpose: 'dependency',
          dependsOn: [second],
        ),
        throwsA(isA<GcmException>()),
      );
      await expectLater(
        () => cleanup.record(
          project: 'other',
          kind: 'image',
          reference: 'demo-one:latest',
          purpose: 'build',
        ),
        throwsA(isA<GcmException>()),
      );
      await File('${temp.path}/demo.json').writeAsString('{broken');
      await expectLater(
        () => cleanup.plan('demo'),
        throwsA(isA<FormatException>()),
      );
      expect(bridge.deleteCalls, 0);
    },
  );

  test('same digest under a different tag protects external usage', () async {
    final old = await recordImage('demo-old:latest');
    await recordImage('demo-new:latest', supersedes: [old]);
    addImage(bridge, 'alias:latest');
    bridge.images.last['digest'] = bridge.images.first['digest'];
    bridge.containers.add(
      snapshotPayload(id: 'outside', image: 'alias:latest', status: 'stopped'),
    );
    final plan = await cleanup.plan('demo');
    expect(plan['candidates'], isEmpty);
    expect((plan['retained'] as List).first['reason'], 'containerReference');
  });

  test(
    'replacement must still exist; name reuse cannot authorize old cleanup',
    () async {
      final old = await recordImage('demo-old:latest');
      await recordImage('demo-new:latest', supersedes: [old]);
      bridge.images.removeLast();
      expect((await cleanup.plan('demo'))['candidates'], isEmpty);
    },
  );
  test(
    'container image identity and dependency are captured from runtime',
    () async {
      final image = await recordImage('demo-base:latest');
      final payload = snapshotPayload(
        id: 'dev',
        image: 'demo-base:latest',
        labels: {'com.ghost233.project': 'demo'},
      );
      ((payload['configuration'] as Map)['image'] as Map)['descriptor'] = {
        'digest': bridge.images.single['digest'],
      };
      bridge.containers.add(payload);
      final row = await cleanup.record(
        project: 'demo',
        kind: 'container',
        reference: 'dev',
        purpose: 'development',
      );
      expect(row['dependsOn'], [image]);
      expect(
        (row['usesImage'] as Map)['digest'],
        bridge.images.single['digest'],
      );
    },
  );
  test(
    'omitting keep preserves it and release targets the record id',
    () async {
      const tag = 'bench/runtime:22';
      const rebound = 'bench/runtime:23';
      final images = ImageService(bridge: bridge, containerService: containers);
      cleanup = ProjectCleanup(containers: containers, images: images);
      addImage(bridge, tag);
      final first = await cleanup.record(
        project: 'zx-bench',
        kind: 'image',
        reference: tag,
        purpose: 'frozen runtime',
        keep: true,
      );
      final updated = await cleanup.record(
        project: 'zx-bench',
        kind: 'image',
        reference: tag,
        purpose: 'frozen runtime, rerun harness',
      );
      expect(updated['id'], first['id']);
      expect(updated['keep'], isTrue);
      await expectLater(
        images.checkDeletion(tag),
        throwsA(
          isA<ImageDeletionBlocked>().having((e) => e.reason, 'reason', 'keep'),
        ),
      );
      final imageId = bridge.images.single['digest'];
      addImage(bridge, rebound);
      bridge.images.last['digest'] = imageId;
      final released = await cleanup.releaseKeep(
        project: 'zx-bench',
        recordId: first['id'] as String,
      );
      expect(released['keep'], isFalse);
      expect(released['reference'], tag);
      await images.delete(tag);
      expect(bridge.deletedImages, [tag]);
    },
  );

  test(
    'unverifiable identity and changed ownership retain the image',
    () async {
      const tag = 'bench/runtime:22';
      final images = ImageService(bridge: bridge, containerService: containers);
      cleanup = ProjectCleanup(containers: containers, images: images);
      addImage(bridge, tag);
      await cleanup.record(
        project: 'zx-bench',
        kind: 'image',
        reference: tag,
        purpose: 'frozen runtime',
        keep: true,
      );
      bridge.imageInspectResponses[tag] = {
        'reference': tag,
        'digest': 'sha256:short',
      };
      await expectLater(
        images.delete(tag),
        throwsA(
          isA<ImageDeletionBlocked>().having(
            (e) => e.reason,
            'reason',
            'identityUnknown',
          ),
        ),
      );
      bridge.imageInspectResponses[tag] = {
        'reference': tag,
        'digest': bridge.images.single['digest'],
        'config': {
          'labels': {'com.ghost233.project': 'other'},
        },
      };
      await expectLater(
        images.delete(tag, expectedProject: 'zx-bench'),
        throwsA(
          isA<ImageDeletionBlocked>().having(
            (e) => e.reason,
            'reason',
            'ownerChanged',
          ),
        ),
      );
      expect(bridge.deletedImages, isEmpty);
    },
  );
}

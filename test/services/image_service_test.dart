import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_models.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';

import 'container_service_test.dart' show snapshotPayload;

/// Service-layer evidence for issue #20 acceptance 3/5: addressing
/// validation, dangling detection, native deletion conflicts,
/// and pull progress/cancel mapping — all against the fake bridge.
void main() {
  late FakeContainerBridge bridge;
  late ImageService service;

  Map<String, Object?> description(
    String reference, {
    String digest = 'sha256:abc123',
    int sizeBytes = 4096,
    String? createdAt = '2026-10-20T08:00:00Z',
  }) => <String, Object?>{
    'reference': reference,
    'digest': digest,
    'mediaType': 'application/vnd.oci.image.index.v1+json',
    'sizeBytes': sizeBytes,
    'createdAt': ?createdAt,
  };

  Map<String, Object?> inspection(String reference) => <String, Object?>{
    'reference': reference,
    'digest': 'sha256:def456',
    'sizeBytes': 7340032,
    'layers': 3,
    'platforms': <String>['linux/arm64', 'linux/amd64'],
    'config': <String, Object?>{
      'env': <String>['PATH=/usr/bin'],
      'entrypoint': <String>['/bin/sh'],
      'cmd': <String>['-c', 'serve'],
      'exposedPorts': <String>['80/tcp'],
      'labels': <String, String>{'org.opencontainers.image.title': 'demo'},
    },
  };

  setUp(() {
    bridge = FakeContainerBridge();
    service = ImageService(bridge: bridge);
  });

  group('validateImageReference', () {
    test('accepts name:tag verbatim', () {
      final parsed = validateImageReference('docker.io/library/alpine:3.19');
      expect(parsed.reference, 'docker.io/library/alpine:3.19');
      expect(parsed.defaultedTag, isFalse);
    });

    test('defaults tag-less input to :latest', () {
      final parsed = validateImageReference('alpine');
      expect(parsed.reference, 'alpine:latest');
      expect(parsed.defaultedTag, isTrue);
    });

    test('treats a registry port as part of the name, not a tag', () {
      final parsed = validateImageReference('127.0.0.1:5056/myapp-go1');
      expect(parsed.reference, '127.0.0.1:5056/myapp-go1:latest');
    });

    test('accepts immutable name@digest references', () {
      final ref = 'alpine@sha256:${'a' * 64}';
      expect(validateImageReference(ref).reference, ref);
    });
    test('accepts digest references from an IPv6 registry', () {
      final ref = '[::1]:5056/gcm-review/image@sha256:${'a' * 64}';
      expect(validateImageReference(ref), (
        reference: ref,
        defaultedTag: false,
      ));
    });
    test('rejects a leading hyphen on digest references', () {
      final ref = '-registry/image@sha256:${'a' * 64}';
      expect(() => validateImageReference(ref), throwsA(isA<GcmException>()));
    });
    test('accepts image IDs', () {
      final ref = 'sha256:${'a' * 64}';
      expect(validateImageReference(ref).reference, ref);
    });
    test('rejects empty input', () {
      expect(() => validateImageReference('  '), throwsA(isA<GcmException>()));
    });
  });

  group('mapImageFailure', () {
    test('marks every bridge failure branch as CLI-sourced', () {
      final cases = <(String, GcmErrorCode)>[
        ('connection invalid', GcmErrorCode.runtimeUnavailable),
        ('failed to decode response', GcmErrorCode.versionMismatch),
        ('permission denied', GcmErrorCode.permissionDenied),
        ('image not found', GcmErrorCode.notFound),
        ('image is in use', GcmErrorCode.conflict),
        ('unexpected response', GcmErrorCode.internal),
      ];

      for (final (message, code) in cases) {
        final error = mapImageFailure(
          BridgeCallException(message),
          operation: 'test',
        );
        expect(error.code, code, reason: message);
        expect(error.source, 'cli', reason: message);
      }
    });
  });

  group('listImages', () {
    test('parses descriptions and flags dangling images', () async {
      bridge.images = [
        description('docker.io/library/alpine:3.19'),
        description('docker.io/library/alpine'), // untagged → dangling
      ];
      final images = await service.listImages();
      expect(images, hasLength(2));
      expect(images[0].isDangling, isFalse);
      expect(images[0].displayReference, 'docker.io/library/alpine:3.19');
      expect(images[1].isDangling, isTrue);
      expect(images[1].displayReference, 'docker.io/library/alpine:<none>');
      expect(images[0].createdAt, DateTime.parse('2026-10-20T08:00:00Z'));
    });

    test('maps XPC failures to RUNTIME_UNAVAILABLE', () {
      bridge.imageListThrows = true;
      expect(
        () => service.listImages(),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.runtimeUnavailable,
          ),
        ),
      );
    });
  });

  group('inspect', () {
    test('returns the config summary', () async {
      const ref = 'docker.io/library/alpine:3.19';
      bridge.imageInspectResponses[ref] = inspection(ref);
      final result = await service.inspect(ref);
      expect(result.layers, 3);
      expect(result.platforms, ['linux/arm64', 'linux/amd64']);
      expect(result.env, ['PATH=/usr/bin']);
      expect(result.entrypoint, ['/bin/sh']);
      expect(result.cmd, ['-c', 'serve']);
      expect(result.exposedPorts, ['80/tcp']);
      expect(result.labels['org.opencontainers.image.title'], 'demo');
      expect(result.sizeBytes, 7340032);
    });

    test('validates the reference before touching the bridge', () async {
      await expectLater(
        service.inspect('invalid image reference'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.invalidArgument,
          ),
        ),
      );
      expect(bridge.calls.where((c) => c.startsWith('imageInspect')), isEmpty);
    });

    test('maps unknown references to NOT_FOUND', () {
      expect(
        () => service.inspect('docker.io/library/ghost:9'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.notFound,
          ),
        ),
      );
    });
  });

  group('delete', () {
    void addDeletableImage(String reference) {
      final digest = 'sha256:${'c' * 64}';
      bridge.images = [description(reference, digest: digest)];
      bridge.imageInspectResponses[reference] = description(
        reference,
        digest: digest,
      );
    }

    test('deletes an unreferenced image', () async {
      const ref = 'docker.io/library/alpine:3.19';
      addDeletableImage(ref);
      await service.delete(ref);
      expect(bridge.deletedImages, [ref]);
      expect(bridge.images, isEmpty);
    });

    test(
      'deletes a tag when Docker accepts it without listing containers',
      () async {
        const ref = 'docker.io/library/nginx:latest';
        addDeletableImage(ref);
        bridge.containerListThrows = true;
        await service.delete(ref);
        expect(bridge.deletedImages, [ref]);
      },
    );

    test(
      'allows deleting when referencing containers use another tag',
      () async {
        const ref = 'docker.io/library/nginx:1.27';
        addDeletableImage(ref);
        bridge.containers = [snapshotPayload(id: 'web')]; // nginx:latest
        await service.delete(ref);
        expect(bridge.deletedImages, [ref]);
      },
    );

    test('maps upstream in-use refusals to CONFLICT', () {
      const ref = 'docker.io/library/alpine:3.19';
      addDeletableImage(ref);
      const refusal = 'conflict: image is being used by stopped container x';
      bridge.imageDeleteFailures[ref] = refusal;
      expect(
        () => service.delete(ref),
        throwsA(
          isA<GcmException>()
              .having((e) => e.code, 'code', GcmErrorCode.conflict)
              .having((e) => e.message, 'message', refusal),
        ),
      );
    });
  });

  group('pull', () {
    test('completes with the pulled image and forwards progress', () async {
      final progress = <ImagePullProgress>[];
      final pullId = service.newPullId();
      // Hold the fake pull open so progress events arrive while the
      // service-side subscription is still alive.
      final blocker = Completer<void>();
      bridge.pullBlocker = blocker;
      final future = service.pull(
        reference: 'alpine:3.19',
        pullId: pullId,
        onProgress: progress.add,
      );
      // The bridge subscribes to the broadcast stream asynchronously; let the
      // microtask queue settle so no progress event is dropped.
      await pumpEventQueue();
      bridge.pullEventsController.add(
        BridgeImagePullEvent(
          pullId: pullId,
          description: '下载中',
          completedBytes: 1024,
          totalBytes: 2048,
          itemsDone: 1,
          itemsTotal: 2,
        ),
      );
      // Other pulls' events are filtered out.
      bridge.pullEventsController.add(
        BridgeImagePullEvent(pullId: 'other', completedBytes: 9),
      );
      await pumpEventQueue();
      blocker.complete();
      final outcome = await future;
      expect(outcome, isA<ImagePullCompleted>());
      final image = (outcome as ImagePullCompleted).image;
      expect(image.reference, 'alpine:3.19');
      expect(progress, hasLength(1));
      expect(progress.single.fraction, 0.5);
      expect(progress.single.description, '下载中');
    });

    test('cancel resolves with ImagePullCancelled', () async {
      bridge.pullHangs = true;
      final pullId = service.newPullId();
      final future = service.pull(reference: 'alpine:3.19', pullId: pullId);
      await pumpEventQueue();
      await service.cancelPull(pullId);
      expect(await future, isA<ImagePullCancelled>());
      expect(bridge.pullCancelCalls, [pullId]);
    });

    test('maps pull failures', () {
      bridge.pullFailure = 'connection invalid';
      expect(
        () => service.pull(reference: 'alpine:3.19'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.runtimeUnavailable,
          ),
        ),
      );
    });
  });

  group('Wave 2a image operations', () {
    test(
      'buildImage, tagImage, pushImage, inspectImage, historyImage',
      () async {
        var changes = 0;
        final svc = ImageService(bridge: bridge, onChanged: () => changes++);
        bridge.imageBuildResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: 'Successfully built demo',
          stderr: '',
        );

        final build = await svc.buildImage(
          contextDir: '/tmp/app',
          dockerfile: 'Dockerfile',
          tag: 'demo:v1',
          buildArgs: const {'MODE': 'release'},
          target: 'runtime',
          noCache: true,
          platform: 'linux/arm64',
        );
        expect(build.tag, 'demo:v1');
        expect(build.output, contains('Successfully built'));
        expect(bridge.imageBuildRequests.single['noCache'], isTrue);
        expect(changes, 1);

        await svc.tagImage('demo:v1', 'demo:latest');
        expect(changes, 2);
        expect(
          () => svc.tagImage('demo:v1', 'sha256:${'a' * 64}'),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.invalidArgument,
            ),
          ),
        );

        bridge.imagePushResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: 'pushed digest',
          stderr: '',
        );
        final push = await svc.pushImage('demo:latest');
        expect(push.reference, 'demo:latest');
        expect(bridge.imagePushCalls, ['demo:latest']);
        expect(changes, 2);

        bridge.imageInspectRawResults['demo:v1'] = BridgeCommandResult(
          exitCode: 0,
          stdout: jsonEncode([
            {'Id': 'sha256:${'b' * 64}', 'Architecture': 'arm64', 'Size': 1024},
          ]),
          stderr: '',
        );
        final raw = await svc.inspectImage('demo:v1');
        expect(raw['Architecture'], 'arm64');

        bridge.imageHistoryResults['demo:v1'] = const BridgeCommandResult(
          exitCode: 0,
          stdout:
              '{"ID":"sha256:1","CreatedAt":"2026-11-01T00:00:00Z","CreatedBy":"CMD [\\"app\\"]","Size":"0B","Comment":""}\n'
              '{"ID":"<missing>","CreatedBy":"COPY . /app","Size":"1.5MB","Comment":"layer"}\n',
          stderr: '',
        );
        final history = await svc.historyImage('demo:v1');
        expect(history, hasLength(2));
        expect(history.first.id, 'sha256:1');
        expect(history.last.sizeBytes, 1500000);
        expect(history.last.comment, 'layer');

        expect(
          () => svc.buildImage(contextDir: 'relative/path'),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.invalidArgument,
            ),
          ),
        );
      },
    );

    test(
      'pruneImages defaults to dangling-only and honors keep retention',
      () async {
        final danglingId = 'sha256:${'c' * 64}';
        final taggedId = 'sha256:${'d' * 64}';
        bridge.images = [
          description(danglingId, digest: danglingId),
          description('app:keep', digest: taggedId),
        ];
        var changes = 0;
        final svc = ImageService(bridge: bridge, onChanged: () => changes++);
        svc.bindImageRetention(
          (ref, id) async => (keep: id == danglingId, project: 'p'),
        );

        await expectLater(
          svc.pruneImages(),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              'keep',
            ),
          ),
        );
        expect(bridge.imagePruneRequests, isEmpty);
        expect(changes, 0);

        final openSvc = ImageService(
          bridge: bridge,
          onChanged: () => changes++,
        );
        openSvc.bindImageRetention(
          (ref, id) async => (keep: id == taggedId, project: 'p'),
        );
        // Tagged keep image does not block dangling-only prune.
        final pruned = await openSvc.pruneImages();
        expect(bridge.imagePruneRequests.single['all'], isFalse);
        expect(pruned.deleted, [danglingId]);
        expect(changes, 1);

        // But all: true is blocked by the tagged keep image.
        await expectLater(
          openSvc.pruneImages(all: true),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              'keep',
            ),
          ),
        );
      },
    );

    test(
      'queryDeletionAudit returns empty without audit and queries SQLite',
      () async {
        expect(service.queryDeletionAudit().entries, isEmpty);
        expect(
          () => service.queryDeletionAudit(
            since: DateTime.utc(2026, 2),
            until: DateTime.utc(2026, 1),
          ),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.invalidArgument,
            ),
          ),
        );
        final dir = await Directory.systemTemp.createTemp('gcm-img-audit-');
        addTearDown(() => dir.delete(recursive: true));
        final audit = ImageDeletionAudit(File('${dir.path}/audit.sqlite3'));
        addTearDown(audit.dispose);
        audit.record(
          source: ImageDeletionSource.service,
          project: 'demo',
          reference: 'demo:v1',
          imageId: 'sha256:${'e' * 64}',
          reason: 'eligible',
          result: ImageDeletionResult.deleted,
        );
        final audited = ImageService(bridge: bridge, deletionAudit: audit);
        final res = audited.queryDeletionAudit(project: 'demo');
        expect(res.total, 1);
        expect(res.entries.single['reference'], 'demo:v1');
      },
    );

    test('v1.2.2 validates NUL/platform, resolves relative dockerfile, hardens pruneImages and audits', () async {
      expect(
        () => validateImageReference('alpine:3.19\u0000'),
        throwsA(isA<GcmException>()),
      );
      expect(
        () => validateImageReference('app\u0000@sha256:${'a' * 64}'),
        throwsA(isA<GcmException>()),
      );
      for (final badPlatform in const [
        '-bad',
        'linux arm64',
        'linux/arm64\u0000',
        'linux/arm64\n',
      ]) {
        await expectLater(
          service.pull(reference: 'alpine:3.19', platform: badPlatform),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.invalidArgument,
            ),
          ),
        );
      }

      // Relative dockerfile resolves against contextDir and blocks traversal.
      await service.buildImage(
        contextDir: '/tmp/app',
        dockerfile: './docker/Dockerfile.prod',
      );
      expect(
        bridge.imageBuildRequests.last['dockerfile'],
        '/tmp/app/docker/Dockerfile.prod',
      );
      for (final badDf in const [
        '../secret/Dockerfile',
        '../app-evil/Dockerfile',
        'sub/../../Dockerfile',
        '.',
        'Dockerfile\u0000',
      ]) {
        await expectLater(
          service.buildImage(contextDir: '/tmp/app', dockerfile: badDf),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.invalidArgument,
            ),
          ),
        );
      }

      // pruneImages fails closed on null or short digest when retention is bound.
      final dir = await Directory.systemTemp.createTemp('gcm-img-prune-');
      addTearDown(() => dir.delete(recursive: true));
      final audit = ImageDeletionAudit(File('${dir.path}/audit.sqlite3'));
      addTearDown(audit.dispose);
      bridge.statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ID":"engine-img"}',
        stderr: '',
      );
      final fullId = 'sha256:${'a' * 64}';
      bridge.images = [
        <String, Object?>{
          'reference': 'sha256:abcdef012345',
          'digest': 'sha256:abcdef012345',
        },
      ];
      final guarded = ImageService(bridge: bridge, deletionAudit: audit)
        ..bindImageRetention((_, _) async => (keep: false, project: null));
      await expectLater(
        guarded.pruneImages(),
        throwsA(
          isA<ImageDeletionBlocked>().having(
            (e) => e.reason,
            'reason',
            'identityUnknown',
          ),
        ),
      );
      bridge.images = [
        <String, Object?>{'reference': 'untagged-null-digest', 'digest': null},
      ];
      await expectLater(
        guarded.pruneImages(),
        throwsA(
          isA<ImageDeletionBlocked>().having(
            (e) => e.reason,
            'reason',
            'identityUnknown',
          ),
        ),
      );

      // Non-keep protections block pruneImages, while kubernetesImageInventoryIncomplete does not.
      bridge.images = [description(fullId, digest: fullId)];
      for (final reason in const [
        'kubernetesPodImageId',
        'composeImageReference',
        'longTermRetention',
        'deletePending',
        'projectReference',
        'pausedThisRun',
      ]) {
        await expectLater(
          guarded.pruneImages(
            readProtection: (_) async => {
              (kind: 'image', identity: fullId): ResourceProtection(
                inUse: reason == 'kubernetesPodImageId',
                retained: true,
                reasons: {reason},
              ),
            },
          ),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              reason,
            ),
          ),
        );
      }
      bridge.imagePruneResult = BridgeCommandResult(
        exitCode: 0,
        stdout:
            'Deleted Images:\nuntagged: old:1\ndeleted: $fullId\n\nTotal reclaimed space: 1MB\n',
        stderr: '',
      );
      await guarded.pruneImages(
        readProtection: (_) async => {
          (kind: 'image', identity: fullId): const ResourceProtection(
            incomplete: true,
            reasons: {'kubernetesImageInventoryIncomplete'},
          ),
        },
      );
      final recorded = audit.query(limit: 10, offset: 0, includeEngineId: true);
      expect(recorded.total, 2);
      expect(
        recorded.entries.map((e) => (e['result'], e['reference'])),
        containsAll([('tagRemoved', 'old:1'), ('deleted', fullId)]),
      );
      expect(recorded.entries.first['engineId'], 'engine-img');
    });

    test('pruneImages(all: true) skips images used by verified running Docker containers only and fails closed', () async {
      final runningImg = 'sha256:${'1' * 64}';
      final otherImg = 'sha256:${'2' * 64}';
      final cid1 = 'a' * 64;
      final cid2 = 'b' * 64;

      Map<String, Object?> dockerContainer({
        required String name,
        required String id,
        required String imageId,
        String status = 'running',
        Map<String, Object?>? state = const <String, Object?>{
          'Status': 'running',
          'Running': true,
          'Paused': false,
          'Restarting': false,
        },
        bool includeDocker = true,
        bool includeHostConfig = true,
        bool autoRemove = false,
      }) {
        final row = snapshotPayload(id: name, status: status);
        if (includeDocker) {
          final docker = <String, Object?>{'Id': id, 'Image': imageId};
          if (state != null) docker['State'] = state;
          if (includeHostConfig) {
            docker['HostConfig'] = <String, Object?>{'AutoRemove': autoRemove};
          }
          (row['configuration']! as Map<String, Object?>)['docker'] = docker;
        }
        return row;
      }

      ImageService buildGuarded(Set<String> keptIds) =>
          ImageService(bridge: bridge)..bindImageRetention(
            (_, id) async => (keep: keptIds.contains(id), project: 'demo'),
          );

      // 1. Running Docker container allows pruneImages(all: true) to skip keep,
      //    builtin, and kubernetesPodImageId on that image ID.
      bridge.images = [description('app:live', digest: runningImg)];
      bridge.containers = [
        dockerContainer(name: 'web', id: cid1, imageId: runningImg),
      ];
      bridge.imagePruneResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Total reclaimed space: 0B\n',
        stderr: '',
      );
      final guarded = buildGuarded({runningImg});
      await guarded.pruneImages(
        all: true,
        readProtection: (_) async => {
          (kind: 'image', identity: runningImg): const ResourceProtection(
            builtin: true,
            inUse: true,
            retained: true,
            reasons: {'keep', 'kubernetesPodImageId', 'longTermRetention'},
          ),
        },
      );
      expect(bridge.imagePruneRequests, hasLength(1));
      expect(bridge.imagePruneRequests.single['all'], isTrue);

      // 2. all: false (dangling) stays strict even when used by a running container.
      bridge.calls.clear();
      bridge.images = [description(runningImg, digest: runningImg)];
      await expectLater(
        guarded.pruneImages(all: false),
        throwsA(
          isA<ImageDeletionBlocked>().having((e) => e.reason, 'reason', 'keep'),
        ),
      );
      expect(bridge.calls, isNot(contains('containerList')));

      // 3. kubernetesPodImageId (inUse: true) without a running Docker container still blocks.
      bridge.images = [description('app:k8s', digest: runningImg)];
      for (final containers in <List<Map<String, Object?>>>[
        const <Map<String, Object?>>[],
        <Map<String, Object?>>[
          dockerContainer(
            name: 'exited',
            id: cid1,
            imageId: runningImg,
            status: 'stopped',
            state: const <String, Object?>{
              'Status': 'exited',
              'Running': false,
            },
          ),
        ],
      ]) {
        bridge.containers = containers;
        await expectLater(
          service.pruneImages(
            all: true,
            readProtection: (_) async => {
              (kind: 'image', identity: runningImg): const ResourceProtection(
                inUse: true,
                retained: true,
                reasons: {'kubernetesPodImageId'},
              ),
            },
          ),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              'kubernetesPodImageId',
            ),
          ),
        );
      }

      // 4. Stopped, created, paused, restarting, and inconsistent states do NOT skip.
      bridge.images = [description('app:keep', digest: runningImg)];
      final nonRunningCases = <(String, Map<String, Object?>)>[
        ('stopped', const {'Status': 'exited', 'Running': false}),
        ('stopped', const {'Status': 'created', 'Running': false}),
        (
          'running',
          const {'Status': 'paused', 'Running': true, 'Paused': true},
        ),
        (
          'running',
          const {'Status': 'restarting', 'Running': true, 'Restarting': true},
        ),
        ('running', const {'Status': 'running', 'Running': false}),
        (
          'running',
          const {'Status': 'running', 'Running': true, 'Paused': true},
        ),
        (
          'running',
          const {'Status': 'running', 'Running': true, 'Restarting': true},
        ),
      ];
      for (final (wireStatus, rawState) in nonRunningCases) {
        bridge.containers = [
          dockerContainer(
            name: 'c',
            id: cid1,
            imageId: runningImg,
            status: wireStatus,
            state: rawState,
          ),
        ];
        await expectLater(
          guarded.pruneImages(all: true),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              'keep',
            ),
          ),
          reason: 'wire=$wireStatus state=$rawState',
        );
      }

      // 5. Failed or incomplete container inventory fails closed (does not skip).
      bridge.containers = [
        dockerContainer(name: 'web', id: cid1, imageId: runningImg),
      ];
      bridge.containerListThrows = true;
      await expectLater(
        guarded.pruneImages(all: true),
        throwsA(
          isA<ImageDeletionBlocked>().having((e) => e.reason, 'reason', 'keep'),
        ),
      );
      bridge.containerListThrows = false;

      final incompleteCases = <String, List<Map<String, Object?>>>{
        'malformed snapshot': const [<String, Object?>{}],
        'missing docker map': [
          dockerContainer(
            name: 'web',
            id: cid1,
            imageId: runningImg,
            includeDocker: false,
          ),
        ],
        'missing state': [
          dockerContainer(
            name: 'web',
            id: cid1,
            imageId: runningImg,
            state: null,
          ),
        ],
        'short docker id': [
          dockerContainer(name: 'web', id: 'abc123', imageId: runningImg),
        ],
        'duplicate docker id': [
          dockerContainer(name: 'web1', id: cid1, imageId: runningImg),
          dockerContainer(name: 'web2', id: cid1, imageId: runningImg),
        ],
        'short image id': [
          dockerContainer(name: 'web', id: cid1, imageId: 'sha256:abc123'),
        ],
      };
      for (final entry in incompleteCases.entries) {
        bridge.containers = entry.value;
        await expectLater(
          guarded.pruneImages(all: true),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              'keep',
            ),
          ),
          reason: entry.key,
        );
      }

      // 6. Another unused keep image or an identityUnknown image still blocks.
      bridge.containers = [
        dockerContainer(name: 'web', id: cid1, imageId: runningImg),
        dockerContainer(
          name: 'old',
          id: cid2,
          imageId: otherImg,
          status: 'stopped',
          state: const {'Status': 'exited', 'Running': false},
        ),
      ];
      bridge.images = [
        description('app:live', digest: runningImg),
        description('app:unused', digest: otherImg),
      ];
      final bothGuarded = buildGuarded({runningImg, otherImg});
      await expectLater(
        bothGuarded.pruneImages(all: true),
        throwsA(
          isA<ImageDeletionBlocked>().having((e) => e.reason, 'reason', 'keep'),
        ),
      );
      bridge.images = [
        description('app:live', digest: runningImg),
        const <String, Object?>{
          'reference': 'app:short',
          'digest': 'sha256:123',
        },
      ];
      await expectLater(
        guarded.pruneImages(all: true),
        throwsA(
          isA<ImageDeletionBlocked>().having(
            (e) => e.reason,
            'reason',
            'identityUnknown',
          ),
        ),
      );

      // 6b. AutoRemove containers and missing HostConfig must NOT be skipped.
      bridge.images = [description('app:live', digest: runningImg)];
      for (final container in [
        dockerContainer(
          name: 'ephem',
          id: cid1,
          imageId: runningImg,
          autoRemove: true,
        ),
        dockerContainer(
          name: 'no-host-cfg',
          id: cid1,
          imageId: runningImg,
          includeHostConfig: false,
        ),
      ]) {
        bridge.containers = [container];
        await expectLater(
          guarded.pruneImages(all: true),
          throwsA(
            isA<ImageDeletionBlocked>().having(
              (e) => e.reason,
              'reason',
              'keep',
            ),
          ),
        );
      }

      // 7. No containerList call when no candidate is kept or protected.
      bridge.calls.clear();
      bridge.images = [description('app:plain', digest: otherImg)];
      final unkept = buildGuarded(const <String>{});
      await unkept.pruneImages(
        all: true,
        readProtection: (_) async => const <ResourceKey, ResourceProtection>{},
      );
      expect(bridge.calls, isNot(contains('containerList')));
      expect(bridge.imagePruneRequests, hasLength(2));
    });
  });
}

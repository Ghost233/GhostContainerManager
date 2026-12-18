import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';

import 'container_service_test.dart' show snapshotPayload;

/// Injects a mounts array into a snapshot payload (CLI 1.5.0 wire shape:
/// `{"destination", "options": ["ro"], "source", "type": {"virtiofs": {}}}`).
Map<String, Object?> payloadWithMounts(
  String id,
  List<Map<String, Object?>> mounts, {
  String status = 'running',
}) {
  final payload = snapshotPayload(
    id: id,
    status: status,
    startedAt: status == 'running' ? '2026-10-20T08:00:05Z' : null,
  );
  (payload['configuration'] as Map<String, Object?>)['mounts'] = mounts;
  return payload;
}

Map<String, Object?> virtiofsMount(
  String source,
  String destination, {
  bool readOnly = false,
}) {
  return <String, Object?>{
    'destination': destination,
    'options': readOnly ? <String>['ro'] : <String>[],
    'source': source,
    'type': <String, Object?>{'virtiofs': <String, Object?>{}},
  };
}

void main() {
  late FakeContainerBridge bridge;
  late MountService service;

  setUp(() {
    bridge = FakeContainerBridge();
    service = MountService(containerService: ContainerService(bridge: bridge));
  });

  test('aggregates one source mounted by two containers', () async {
    bridge.containers = [
      payloadWithMounts('web', [
        virtiofsMount('/Users/x/site', '/usr/share', readOnly: true),
      ]),
      payloadWithMounts('db', [virtiofsMount('/Users/x/site', '/data')]),
    ];

    final mounts = await service.listMounts();

    expect(mounts, hasLength(1));
    final mount = mounts.single;
    expect(mount.name, '/Users/x/site');
    expect(mount.type, 'virtiofs');
    expect(mount.source, '/Users/x/site');
    expect(mount.usedBy, hasLength(2));
    expect(mount.usedBy[0].containerId, 'web');
    expect(mount.usedBy[0].destination, '/usr/share');
    expect(mount.usedBy[0].readOnly, isTrue);
    expect(mount.usedBy[1].containerId, 'db');
    expect(mount.usedBy[1].readOnly, isFalse);
    expect(mount.fullyReadOnly, isFalse); // db mounts it read-write
  });

  test('tmpfs mounts are keyed tmpfs:<destination> with null source', () async {
    bridge.containers = [
      payloadWithMounts('web', [
        <String, Object?>{
          'destination': '/cache',
          'options': <String>[],
          'type': <String, Object?>{'tmpfs': <String, Object?>{}},
        },
      ]),
    ];

    final mount = (await service.listMounts()).single;

    expect(mount.name, 'tmpfs:/cache');
    expect(mount.type, 'tmpfs');
    expect(mount.source, isNull);
    expect(mount.usedBy.single.readOnly, isFalse);
    expect(mount.fullyReadOnly, isFalse);
  });

  test('stopped containers contribute their mounts too', () async {
    bridge.containers = [
      payloadWithMounts('db', [
        virtiofsMount('/Users/x/data', '/data'),
      ], status: 'stopped'),
    ];

    final mounts = await service.listMounts();

    expect(mounts.single.usedBy.single.containerId, 'db');
  });

  test('no mounts anywhere → empty list', () async {
    bridge.containers = [snapshotPayload(id: 'web')];

    expect(await service.listMounts(), isEmpty);
  });

  test(
    'inspectMount returns the aggregate; unknown name → NOT_FOUND',
    () async {
      bridge.containers = [
        payloadWithMounts('web', [
          virtiofsMount('/Users/x/site', '/usr/share', readOnly: true),
        ]),
      ];

      final mount = await service.inspectMount('/Users/x/site');
      expect(mount.usedBy.single.containerId, 'web');
      expect(mount.fullyReadOnly, isTrue);

      await expectLater(
        service.inspectMount('/nope'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.notFound,
          ),
        ),
      );
    },
  );

  test('listVolumes batches volume inspect in chunks instead of N+1', () async {
    final inspectCalls = <List<String>>[];
    final names = List.generate(105, (i) => 'vol-$i');
    final customBridge = _BatchVolumeBridge(
      volumeNames: names,
      onInspect: inspectCalls.add,
    );
    var changedCalled = false;
    final mountSvc = MountService(
      containerService: ContainerService(bridge: customBridge),
      bridge: customBridge,
      onChanged: () => changedCalled = true,
    );
    mountSvc.onChanged?.call();
    expect(changedCalled, isTrue);

    final volumes = await mountSvc.listVolumes(const []);
    expect(volumes, hasLength(105));
    expect(inspectCalls, hasLength(2));
    expect(inspectCalls[0], hasLength(100));
    expect(inspectCalls[1], hasLength(5));
  });

  group('Wave 2a volume mutations', () {
    test(
      'createVolume, inspectVolume, deleteVolume, and pruneVolumes',
      () async {
        var changes = 0;
        bridge.statusResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"ID":"engine-1","DockerRootDir":"/engine/data"}',
          stderr: '',
        );
        final mountSvc = MountService(
          containerService: ContainerService(bridge: bridge),
          bridge: bridge,
          onChanged: () => changes++,
        );

        final created = await mountSvc.createVolume(
          name: 'app-data',
          driver: 'local',
          labels: const {'env': 'dev'},
          opts: const {'type': 'none'},
        );
        expect(created.name, 'app-data');
        expect(created.driver, 'local');
        expect(created.labels, {'env': 'dev'});
        expect(created.options, {'type': 'none'});
        expect(changes, 1);

        // Missing volume delete fails without force, succeeds as no-op with force.
        await expectLater(
          mountSvc.deleteVolume('missing-vol'),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.notFound,
            ),
          ),
        );
        await mountSvc.deleteVolume('missing-vol', force: true);

        // Mounted volume is blocked.
        bridge.containers = [
          payloadWithMounts('web', [
            <String, Object?>{
              'destination': '/data',
              'options': <String>[],
              'source': 'app-data',
              'type': <String, Object?>{'volume': <String, Object?>{}},
            },
          ]),
        ];
        await expectLater(
          mountSvc.deleteVolume('app-data'),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
        bridge.containers = [];

        // Protection callback blocks retained volumes.
        await expectLater(
          mountSvc.deleteVolume(
            'app-data',
            readProtection: (_) async => {
              (kind: 'volume', identity: 'app-data'): const ResourceProtection(
                retained: true,
                reasons: {'keep'},
              ),
            },
          ),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );

        await mountSvc.deleteVolume('app-data');
        expect(bridge.deletedVolumes.single, (name: 'app-data', force: false));
        expect(changes, 2);

        // Prune honors protection callback and emits onChanged on success.
        await mountSvc.createVolume(name: 'scratch');
        changes = 0;
        await expectLater(
          mountSvc.pruneVolumes(
            readProtection: (_) async => {
              (kind: 'volume', identity: 'scratch'): const ResourceProtection(
                retained: true,
              ),
            },
          ),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
        final pruned = await mountSvc.pruneVolumes(all: true);
        expect(pruned.deletedVolumes, ['scratch']);
        expect(bridge.volumePruneRequests.single['all'], isTrue);
        expect(changes, 1);
      },
    );
  });
}

class _BatchVolumeBridge extends FakeContainerBridge {
  _BatchVolumeBridge({required this.volumeNames, required this.onInspect});

  final List<String> volumeNames;
  final void Function(List<String>) onInspect;

  @override
  BridgeCommandResult get statusResult => const BridgeCommandResult(
    exitCode: 0,
    stdout: '{"ID":"engine-1","DockerRootDir":"/engine/data"}',
    stderr: '',
  );

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    if (arguments.length >= 2 &&
        arguments[0] == 'volume' &&
        arguments[1] == 'ls') {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: volumeNames.join('\n'),
        stderr: '',
      );
    }
    if (arguments.length >= 2 &&
        arguments[0] == 'volume' &&
        arguments[1] == 'inspect') {
      final batch = arguments.sublist(2);
      onInspect(batch);
      return BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode([
          for (final name in batch)
            {
              'Name': name,
              'Driver': 'local',
              'Scope': 'local',
              'Mountpoint': '/var/lib/docker/volumes/$name/_data',
              'CreatedAt': '2026-11-01T00:00:00Z',
              'Labels': <String, String>{},
              'Options': null,
            },
        ]),
        stderr: '',
      );
    }
    return super.cliRun(arguments, timeout: timeout);
  }
}

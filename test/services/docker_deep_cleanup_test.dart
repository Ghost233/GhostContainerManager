import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/docker_volume_identity.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';

void main() {
  test(
    'desktop volume grouping observes the outer cleanup retention guard',
    () async {
      final fixture = await _Fixture.create();
      final candidate = await fixture.candidate();
      final key = (kind: 'volume', identity: candidate['identity']! as String);
      Future<ResourceProtection?> observe() async => (await fixture.cleanup
          .readResourceProtection(fixture.registry, 'volume', null))[key];
      expect((await observe())?.group, ResourceProtectionGroup.reclaimable);
      await fixture.registry.setCleanupPolicy(
        fixture.path,
        expectedIdentity: (await fixture.registry.directoryIdentity(
          fixture.path,
        ))!,
        longTermRetention: true,
      );
      final protection = await observe();
      expect(protection?.group, ResourceProtectionGroup.retained);
      expect(protection?.reasons, contains('longTermRetention'));
      expect(fixture.removals, isEmpty);
    },
  );

  test(
    'Docker readback distinguishes verified absence from unknown data',
    () async {
      final fixture = await _Fixture.create();
      final volume = await fixture.candidate();
      fixture.present = false;
      final result = await fixture.cleanup.observeDockerDeepCleanup(volume);
      expect(result['observation'], 'absent');
      expect(result['volume'], 'absent');
      expect(result['data'], 'unknown');
      expect(result['snapshot'], 'unknown');
    },
  );

  test(
    'verified registered volume uses non-force deletion after journaling',
    () async {
      final fixture = await _Fixture.create();
      final candidate = await fixture.candidate();
      final result = await fixture.execute(candidate, () async {
        expect(fixture.removals, isEmpty);
      });
      expect(result.status, RetainedCleanupStatus.deleted);
      expect(fixture.removals, [
        ['volume', 'rm', 'fixture_data'],
      ]);
    },
  );

  test('same-name replacement after approval is preserved', () async {
    final fixture = await _Fixture.create();
    final candidate = await fixture.candidate();
    fixture.replaceVolume();
    final result = await fixture.execute(candidate, () async {
      fail('Identity drift should be caught before journaling');
    });
    expect(result.reason, 'identityChanged');
    expect(fixture.removals, isEmpty);
  });

  test('same-name replacement during journaling is preserved', () async {
    final fixture = await _Fixture.create();
    final candidate = await fixture.candidate();
    final result = await fixture.execute(candidate, () async {
      fixture.replaceVolume();
    });
    expect(result.reason, 'identityChanged');
    expect(fixture.removals, isEmpty);
  });

  test('an unreferenced volume remains eligible with 211 containers', () async {
    final fixture = await _Fixture.create();
    fixture.otherContainers.addAll([
      for (var i = 1; i <= 211; i++) i.toRadixString(16).padLeft(64, '0'),
    ]);
    expect((await fixture.candidate())['reference'], _name);
  });

  group('an incomplete mount projection cannot approve cleanup', () {
    final other = 'c' * 64;
    final first = jsonEncode({'Id': _member, 'Mounts': []});
    final second = jsonEncode({'Id': other, 'Mounts': []});
    final cases = {
      'missing row': first,
      'duplicate identity': '$first\n$first',
      'unexpected identity':
          '$first\n${jsonEncode({'Id': 'd' * 64, 'Mounts': []})}',
      'missing mount array': '$first\n${jsonEncode({'Id': other})}',
      'malformed JSON': '$first\n${second.substring(0, second.length - 1)}',
      'bridge flagged truncation': '$first\n$second',
    };
    for (final entry in cases.entries) {
      test(entry.key, () async {
        final fixture = await _Fixture.create();
        fixture.otherContainers.addAll([_member, other]);
        fixture.inspectOverride = BridgeCommandResult(
          exitCode: 0,
          stdout: entry.value,
          stderr: '',
          outputMayBeIncomplete: entry.key == 'bridge flagged truncation',
        );
        final preview = await fixture.cleanup.assessDockerDeepCleanup(
          fixture.registry,
          fixture.path,
        );
        expect(preview.candidates, isEmpty);
        expect(
          preview.unavailable.single['reason'],
          'dockerVolumeInventoryIncomplete',
        );
        expect(fixture.removals, isEmpty);
      });
    }
  });

  test(
    'a new stopped container bind under the volume blocks deletion',
    () async {
      final fixture = await _Fixture.create();
      final candidate = await fixture.candidate();
      final result = await fixture.execute(candidate, () async {
        fixture.mounts.add({
          'Type': 'bind',
          'Source': '/var/lib/docker/volumes/fixture_data/_data/subdir',
          'Destination': '/mnt',
        });
      });
      expect(result.reason, 'attachedContainer');
      expect(fixture.removals, isEmpty);
    },
  );

  test('a new static Compose reference blocks deletion', () async {
    final fixture = await _Fixture.create();
    final candidate = await fixture.candidate();
    final result = await fixture.execute(candidate, () async {
      fixture.staticReferences.add('another-project/data');
    });
    expect(result.reason, 'composeVolumeReference');
    expect(fixture.removals, isEmpty);
  });

  test('expiry after journaling blocks deletion', () async {
    final fixture = await _Fixture.create();
    final candidate = await fixture.candidate();
    var approved = true;
    final result = await fixture.cleanup.executeDockerDeepCleanup(
      fixture.registry,
      fixture.path,
      candidate,
      () async => approved = false,
      approvalCurrent: () => approved,
    );
    expect(result.reason, 'planExpired');
    expect(fixture.removals, isEmpty);
  });

  test(
    'creation provenance alone cannot approve a volume without B release',
    () async {
      final fixture = await _Fixture.create(includeRelease: false);
      final preview = await fixture.cleanup.assessDockerDeepCleanup(
        fixture.registry,
        fixture.path,
      );
      expect(preview.candidates, isEmpty);
      expect(preview.retained.single['reason'], 'workspaceReleaseUnverified');
    },
  );

  test('skips composeProjectBusy operationPending only when #gcmHeldComposeProject matches', () async {
    final fixture = await _Fixture.create();
    final candidate = await fixture.candidate();
    final key = (kind: 'volume', identity: candidate['identity']! as String);
    final acquired = Completer<void>();
    final release = Completer<void>();
    final holder = fixture.registry.withComposeProjectLock('fixture', () async {
      acquired.complete();
      await release.future;
    });
    await acquired.future;
    try {
      final withoutZone = (await fixture.cleanup.readResourceProtection(
        fixture.registry,
        'volume',
        null,
      ))[key];
      expect(withoutZone?.reasons, contains('operationPending'));

      final otherZone = await runZoned(
        () async => (await fixture.cleanup.readResourceProtection(
          fixture.registry,
          'volume',
          null,
        ))[key],
        zoneValues: const <Object, Object>{#gcmHeldComposeProject: 'other'},
      );
      expect(otherZone?.reasons, contains('operationPending'));

      final matchingZone = await runZoned(
        () async => (await fixture.cleanup.readResourceProtection(
          fixture.registry,
          'volume',
          null,
        ))[key],
        zoneValues: const <Object, Object>{#gcmHeldComposeProject: 'fixture'},
      );
      expect(matchingZone?.reasons, isNot(contains('operationPending')));
      expect(matchingZone?.group, ResourceProtectionGroup.reclaimable);
    } finally {
      release.complete();
      await holder;
    }
  });
}

const _engine = 'fixture';
const _name = 'fixture_data';
final _member = 'b' * 64;

class _Fixture {
  _Fixture(this.path, this.registry);

  final String path;
  final DirectoryRegistry registry;
  late ProjectCleanup cleanup;
  var present = true;
  final mounts = <Map<String, Object?>>[];
  final otherContainers = <String>[];
  BridgeCommandResult? inspectOverride;
  final staticReferences = <String>[];
  final removals = <List<String>>[];
  final volume = <String, Object?>{
    'Name': _name,
    'CreatedAt': '2026-01-01T00:00:00Z',
    'Mountpoint': '/var/lib/docker/volumes/fixture_data/_data',
    'Driver': 'local',
    'Scope': 'local',
    'Options': null,
    'Labels': {
      'com.docker.compose.project': 'fixture',
      'com.docker.compose.volume': 'data',
    },
  };

  static Future<_Fixture> create({bool includeRelease = true}) async {
    final directory = await Directory.systemTemp.createTemp('gcm-docker-deep-');
    addTearDown(() => directory.delete(recursive: true));
    final path = await directory.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    final fixture = _Fixture(path, registry);
    final bridge = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ID":"fixture"}',
        stderr: '',
      );
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    fixture.cleanup = ProjectCleanup(
      containers: containers,
      images: ImageService(bridge: bridge),
      runWorkspaceDocker: fixture.run,
      readWorkspaceVolumeReferences: (_, _, _, _) async =>
          fixture.staticReferences,
    );
    final fingerprint = dockerVolumeIdentity(fixture.volume, _engine)!;
    await registry.registerContainers(
      path,
      [_member],
      volumes: {fingerprint: _name},
    );
    if (includeRelease) {
      await registry.reclaimRetainedContainer(
        path,
        _member,
        planId: 'b-release',
        reference: 'fixture-app-1',
        source: RetainedCleanupSource.manual,
        time: DateTime.utc(2026, 1, 2),
        expectedDirectoryIdentity: (await registry.directoryIdentity(path))!,
        workspaceKind: 'container',
        reclaim: (_, _, beforeDelete) async {
          await beforeDelete(
            engineId: _engine,
            workspaceVolumes: [
              {
                'reference': _name,
                'identity': fingerprint,
                'composeProject': 'fixture',
                'composeVolumeRole': 'data',
              },
            ],
          );
          return (
            status: RetainedCleanupStatus.deleted,
            reason: 'absenceVerified',
          );
        },
      );
    }
    return fixture;
  }

  Future<Map<String, Object?>> candidate() async {
    final preview = await cleanup.assessDockerDeepCleanup(registry, path);
    expect(preview.unavailable, isEmpty);
    return preview.candidates.single;
  }

  void replaceVolume() => volume['CreatedAt'] = '2026-01-03T00:00:00Z';

  Future<RetainedCleanupOutcome> execute(
    Map<String, Object?> candidate,
    Future<void> Function() journal,
  ) => cleanup.executeDockerDeepCleanup(registry, path, candidate, journal);

  Future<BridgeCommandResult> run(List<String> command) async {
    if (command case ['container', 'inspect', '--format', ...]
        when inspectOverride != null) {
      return inspectOverride!;
    }
    final output = switch (command) {
      ['volume', 'ls', '--quiet'] => present ? '$_name\n' : '',
      ['volume', 'inspect', _name] => jsonEncode([volume]),
      ['container', 'ls', '--all', '--quiet', '--no-trunc'] => [
        if (mounts.isNotEmpty) _member,
        ...otherContainers,
      ].join('\n'),
      [
        'container',
        'inspect',
        '--format',
        '{"Id":{{json (index . "Id")}},"Mounts":{{json (index . "Mounts")}}}',
        ...final ids,
      ] =>
        ids.map((id) => jsonEncode(_mountProjection(id))).join('\n'),
      ['container', 'inspect', ...final ids] =>
        const JsonEncoder.withIndent('    ').convert([
          for (final id in ids)
            {
              ..._mountProjection(id),
              'State': {'Status': 'exited'},
              'Config': {
                'Env': [for (var i = 0; i < 230; i++) 'FIXTURE_$i=value'],
              },
            },
        ]),
      ['volume', 'rm', _name] => _remove(command),
      _ => throw StateError('Unexpected command $command'),
    };
    final lines = const LineSplitter().convert(output);
    return BridgeCommandResult(
      exitCode: 0,
      stdout: lines.length <= 5000 ? output : lines.take(5000).join('\n'),
      stderr: '',
      outputMayBeIncomplete: lines.length > 5000,
    );
  }

  Map<String, Object?> _mountProjection(String id) => {
    'Id': id,
    'Mounts': id == _member ? mounts : [],
  };

  String _remove(List<String> command) {
    removals.add(command);
    present = false;
    return _name;
  }
}

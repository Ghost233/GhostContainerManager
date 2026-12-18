import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:ghost_container_manager/services/errors.dart';

void main() {
  test(
    'Docker readiness accepts independent client and server versions',
    () async {
      final bridge = FakeContainerBridge();
      final service = SystemService(bridge: bridge);
      expect((await service.checkReadiness()).ready, isTrue);
      expect(
        bridge.calls,
        containsAll(['locateBinary', 'systemVersion', 'systemStatus']),
      );
      expect(bridge.calls.where((c) => c.contains('kernel')), isEmpty);
    },
  );
  test(
    'missing CLI and disconnected endpoints remain separate failures',
    () async {
      final bridge = FakeContainerBridge()..binaryPath = null;
      final service = SystemService(bridge: bridge);
      expect(
        (await service.checkReadiness()).level,
        ReadinessLevel.notInstalled,
      );
      bridge.binaryPath = '/bin/docker';
      bridge.statusResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Cannot connect to Docker daemon',
      );
      expect(
        (await service.checkReadiness()).level,
        ReadinessLevel.serviceNotRunning,
      );
      await expectLater(service.start(), throwsA(isA<GcmException>()));
    },
  );
  test(
    'engine lifecycle and host data directory are not controlled implicitly',
    () async {
      final bridge = FakeContainerBridge();
      final service = SystemService(bridge: bridge);
      expect((await service.start()).status, 'running');
      await expectLater(service.stop(), throwsA(isA<GcmException>()));
      await expectLater(
        service.setAppRoot('/host/path'),
        throwsA(isA<GcmException>()),
      );
      expect(
        bridge.calls.where(
          (c) => c.startsWith('systemStop') || c.startsWith('systemStart'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'status reuses checkReadiness and coalesces concurrent docker info',
    () async {
      final gate = Completer<BridgeCommandResult>();
      final bridge = _SingleFlightStatusBridge(gate);
      final service = SystemService(bridge: bridge);

      final f1 = service.status();
      final f2 = service.checkReadiness();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.statusCalls, 1);

      gate.complete(
        const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"ContainersRunning":1,"Containers":2,"Images":3,"DockerRootDir":"/engine/data"}',
          stderr: '',
        ),
      );
      final (s, r) = await (f1, f2).wait;
      expect(s.statusData?.appRoot, '/engine/data');
      expect(r.ready, isTrue);
      expect(bridge.statusCalls, 1);
    },
  );

  group('Wave 2a system operations', () {
    test('diskUsage parses NDJSON summary and verbose object', () async {
      final bridge = FakeContainerBridge()
        ..diskUsageResult = const BridgeCommandResult(
          exitCode: 0,
          stdout:
              '{"Type":"Images","TotalCount":"3","Active":"1","Size":"200MB","Reclaimable":"100MB (50%)"}\n'
              '{"Type":"Local Volumes","TotalCount":2,"Active":1,"Size":"50MB","Reclaimable":"0B"}\n',
          stderr: '',
        );
      final service = SystemService(bridge: bridge);
      final df = await service.diskUsage();
      expect(df.entries, hasLength(2));
      expect(df.images?.totalCount, 3);
      expect(df.images?.sizeBytes, 200000000);
      expect(df.images?.reclaimableBytes, 100000000);
      expect(df.volumes?.sizeBytes, 50000000);
      expect(df.totalSizeBytes, 250000000);
      expect(df.totalReclaimableBytes, 100000000);

      bridge.diskUsageResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"Images":[{"Repository":"alpine"}]}',
        stderr: '',
      );
      final verbose = await service.diskUsage(verbose: true);
      expect(verbose.verbose, isTrue);
      expect(verbose.raw?['Images'], isA<List<Object?>>());
    });

    test('info aggregates context, compose version, and engine info', () async {
      final bridge = FakeContainerBridge()
        ..statusResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"ID":"eng-1","Name":"orbstack","ServerVersion":"28.1.0","OperatingSystem":"OrbStack","OSType":"linux","Architecture":"aarch64","NCPU":8,"MemTotal":8589934592,"Driver":"overlay2","DockerRootDir":"/var/lib/docker","Containers":4,"ContainersRunning":2,"ContainersPaused":1,"ContainersStopped":1,"Images":7}',
          stderr: '',
        )
        ..contextShowResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: 'orbstack\n',
          stderr: '',
        )
        ..composeVersionResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"version":"v2.32.4"}',
          stderr: '',
        );
      final service = SystemService(bridge: bridge);
      final info = await service.info();
      expect(info.context, 'orbstack');
      expect(info.composeVersion, 'v2.32.4');
      expect(info.engine.id, 'eng-1');
      expect(info.engine.architecture, 'aarch64');
      expect(info.engine.cpus, 8);
      expect(info.engine.containersPaused, 1);

      // Context/compose failures degrade gracefully to null.
      bridge.contextShowResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'no context',
      );
      bridge.composeVersionResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'no compose',
      );
      final degraded = await service.info();
      expect(degraded.context, isNull);
      expect(degraded.composeVersion, isNull);
      expect(degraded.engine.serverVersion, '28.1.0');
    });

    test('listContexts parses NDJSON contexts', () async {
      final bridge = FakeContainerBridge()
        ..contextsResult = const BridgeCommandResult(
          exitCode: 0,
          stdout:
              '{"Name":"default","Current":false,"Description":"Default","DockerEndpoint":"unix:///var/run/docker.sock"}\n'
              '{"Name":"orbstack","Current":true,"Description":"OrbStack","DockerEndpoint":"unix:///Users/x/.orbstack/run/docker.sock","Error":""}\n',
          stderr: '',
        );
      final service = SystemService(bridge: bridge);
      final contexts = await service.listContexts();
      expect(contexts, hasLength(2));
      expect(contexts.last.name, 'orbstack');
      expect(contexts.last.current, isTrue);
      expect(contexts.last.error, isNull);
    });

    test(
      'pruneSystem and builderPrune parse output and notify onChanged',
      () async {
        final bridge = FakeContainerBridge()
          ..systemPruneResult = const BridgeCommandResult(
            exitCode: 0,
            stdout: 'Deleted Containers:\nc1\n\nDeleted Networks:\nn1\n\nDeleted Images:\ndeleted: sha256:1\n\nTotal reclaimed space: 12MB\n',
            stderr: '',
          )
          ..builderPruneResult = const BridgeCommandResult(
            exitCode: 0,
            stdout: 'Deleted build cache objects:\nb1\nb2\n\nTotal: 5MB\n',
            stderr: '',
          );
        var changes = 0;
        final service = SystemService(
          bridge: bridge,
          onChanged: () => changes++,
        );

        final sys = await service.pruneSystem();
        expect(bridge.systemPruneRequests.single['all'], isFalse);
        expect(bridge.systemPruneRequests.single['volumes'], isFalse);
        expect(sys.deletedContainers, ['c1']);
        expect(sys.deletedNetworks, ['n1']);
        expect(sys.deletedImages, ['deleted: sha256:1']);
        expect(sys.reclaimedBytes, 12000000);
        expect(changes, 1);

        final bld = await service.builderPrune(all: true);
        expect(bridge.builderPruneRequests.single['all'], isTrue);
        expect(bld.deletedCaches, ['b1', 'b2']);
        expect(bld.reclaimedBytes, 5000000);
        expect(changes, 2);
      },
    );

    test('pruneSystem invokes guardPrune before calling bridge', () async {
      final bridge = FakeContainerBridge();
      final seen = <({bool all, bool volumes})>[];
      final service = SystemService(
        bridge: bridge,
        guardPrune: ({required bool all, required bool volumes}) async {
          seen.add((all: all, volumes: volumes));
          throw const GcmException(GcmErrorCode.conflict, 'protected');
        },
      );
      await expectLater(
        service.pruneSystem(all: true, volumes: false),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
      expect(seen, [(all: true, volumes: false)]);
      expect(bridge.systemPruneRequests, isEmpty);

      // Per-call guardPrune overrides constructor guardPrune.
      await service.pruneSystem(
        all: false,
        volumes: true,
        guardPrune: ({required bool all, required bool volumes}) async {
          seen.add((all: all, volumes: volumes));
        },
      );
      expect(seen.last, (all: false, volumes: true));
      expect(bridge.systemPruneRequests, hasLength(1));
    });

    test(
      'exit-0 docker info with ServerErrors is treated as unavailable',
      () async {
        final bridge = FakeContainerBridge()
          ..statusResult = const BridgeCommandResult(
            exitCode: 0,
            stdout: '{"ServerErrors":["Cannot connect to the Docker daemon"]}',
            stderr: '',
          );
        final service = SystemService(bridge: bridge);
        final status = await service.status();
        expect(status.readiness.level, ReadinessLevel.serviceNotRunning);
        expect(status.statusData, isNull);
        await expectLater(
          service.info(),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.runtimeUnavailable,
            ),
          ),
        );
      },
    );
  });
}

class _SingleFlightStatusBridge extends FakeContainerBridge {
  _SingleFlightStatusBridge(this._gate);

  final Completer<BridgeCommandResult> _gate;
  int statusCalls = 0;

  @override
  Future<BridgeCommandResult> systemStatus() {
    statusCalls++;
    return _gate.future;
  }
}

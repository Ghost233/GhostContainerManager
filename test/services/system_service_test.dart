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

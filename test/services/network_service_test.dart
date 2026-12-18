import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';

import 'container_service_test.dart' show snapshotPayload;

void main() {
  group('parseNetworkList', () {
    test('parses builtin + custom networks with subnets and labels', () {
      const json =
          '[{"Name":"bridge","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[{"Subnet":"192.168.64.0/24","Gateway":"192.168.64.1"}]}},{"Name":"backend","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}}]';

      final networks = NetworkService.parseNetworkList(json);

      expect(networks, hasLength(2));
      expect(networks[0].id, 'bridge');
      expect(networks[0].builtin, isTrue);
      expect(networks[0].subnet, '192.168.64.0/24');
      expect(networks[0].gateway, '192.168.64.1');
      expect(networks[1].id, 'backend');
      expect(networks[1].builtin, isFalse);
      expect(networks[1].subnet, isNull);
    });

    test('non-JSON output → INTERNAL', () {
      expect(
        () => NetworkService.parseNetworkList('not json'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.internal,
          ),
        ),
      );
    });
  });

  group('listNetworks / getNetwork', () {
    late FakeContainerBridge bridge;
    late NetworkService service;

    setUp(() {
      bridge = FakeContainerBridge()
        ..networkListResult = const BridgeCommandResult(
          exitCode: 0,
          stdout: '[{"Name":"bridge","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[{"Subnet":"192.168.64.0/24","Gateway":"192.168.64.1"}]}},{"Name":"backend","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}}]',
          stderr: '',
        );
      service = NetworkService(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
      );
    });

    test('joins member counts from container snapshots', () async {
      // web attaches to "default" (snapshotPayload default), other has none.
      bridge.containers = [
        snapshotPayload(id: 'web'),
        snapshotPayload(id: 'other', ip: null),
      ];

      final networks = await service.listNetworks();

      expect(networks, hasLength(2));
      expect(networks[0].id, 'bridge');
      expect(networks[0].containerCount, 1);
      expect(networks[0].builtin, isTrue);
      expect(networks[1].id, 'backend');
      expect(networks[1].containerCount, 0);
      expect(bridge.calls, contains('networkList'));
    });

    test(
      'getNetwork inspects directly without full networkList scan',
      () async {
        bridge.containers = [snapshotPayload(id: 'web')];
        bridge.networkInspectResults['bridge'] = const BridgeCommandResult(
          exitCode: 0,
          stdout: '[{"Name":"bridge","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[{"Subnet":"192.168.64.0/24","Gateway":"192.168.64.1"}]}}]',
          stderr: '',
        );

        final detail = await service.getNetwork('bridge');
        expect(detail.containers, hasLength(1));
        expect(detail.containers.single.containerId, 'web');
        expect(detail.containers.single.hostname, 'web');
        expect(bridge.calls, contains('networkInspect:bridge'));
        expect(bridge.calls, isNot(contains('networkList')));

        await expectLater(
          service.getNetwork('nope'),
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

    test('CLI failure surfaces as INTERNAL with stderr hint', () async {
      bridge.networkListResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error: service unavailable',
      );

      await expectLater(
        service.listNetworks(),
        throwsA(
          isA<GcmException>()
              .having((e) => e.code, 'code', GcmErrorCode.internal)
              .having((e) => e.source, 'source', 'cli')
              .having((e) => e.hint, 'hint', 'Error: service unavailable'),
        ),
      );
    });
  });

  group('Wave 2a network mutations', () {
    test('createNetwork, deleteNetwork (blocks builtin), connect, disconnect, prune', () async {
      final bridgeId = '1' * 64;
      final bridge = FakeContainerBridge()
        ..networkListResult = BridgeCommandResult(
          exitCode: 0,
          stdout:
              '[{"Name":"bridge","Id":"$bridgeId","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}}]',
          stderr: '',
        );
      var changes = 0;
      final service = NetworkService(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
        onChanged: () => changes++,
      );

      final created = await service.createNetwork(
        name: 'app-net',
        driver: 'bridge',
        subnet: '10.20.0.0/24',
        gateway: '10.20.0.1',
        internal: true,
        labels: const {'tier': 'api'},
      );
      expect(created.id, 'app-net');
      expect(created.subnet, '10.20.0.0/24');
      expect(created.gateway, '10.20.0.1');
      expect(changes, 1);

      // Gateway without subnet rejected.
      await expectLater(
        service.createNetwork(name: 'bad-net', gateway: '10.20.0.1'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.invalidArgument,
          ),
        ),
      );

      // Built-in networks blocked by name and by full native ID.
      for (final builtin in ['bridge', 'host', 'none', bridgeId]) {
        await expectLater(
          service.deleteNetwork(builtin),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
      }
      expect(bridge.deletedNetworks, isEmpty);

      await service.connectContainer('app-net', 'web', aliases: const ['api']);
      expect(bridge.networkConnectRequests.single['aliases'], ['api']);
      expect(changes, 2);

      await service.disconnectContainer('app-net', 'web', force: true);
      expect(bridge.networkDisconnectRequests.single['force'], isTrue);
      expect(changes, 3);

      await service.deleteNetwork('app-net');
      expect(bridge.deletedNetworks, [created.nativeId]);
      expect(changes, 4);

      await service.createNetwork(name: 'temp-net');
      changes = 0;
      final pruned = await service.pruneNetworks();
      expect(pruned.deletedNetworks, ['temp-net']);
      expect(changes, 1);
    });

    test('validates getNetwork id and enforces builtinRoleLabel, short IDs, and readProtection', () async {
      final bridgeId = '1' * 64;
      final roleId = '2' * 64;
      final bridge = FakeContainerBridge()
        ..networkListResult = BridgeCommandResult(
          exitCode: 0,
          stdout:
              '[{"Name":"bridge","Id":"$bridgeId","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}},'
              '{"Name":"sys-net","Id":"$roleId","Scope":"local","Driver":"bridge","Labels":{"com.ghost233.resource.role":"system"},"IPAM":{"Config":[]}}]',
          stderr: '',
        );
      final service = NetworkService(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
      );

      await expectLater(
        service.getNetwork('--format=json'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.invalidArgument,
          ),
        ),
      );

      // Short ID matching builtin bridge is blocked.
      await expectLater(
        service.deleteNetwork(bridgeId.substring(0, 12)),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
      // builtinRoleLabel is blocked in delete and prune.
      await expectLater(
        service.deleteNetwork('sys-net'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
      await expectLater(
        service.pruneNetworks(),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );

      // Predefined bridge/host/none builtin protection does not block pruneNetworks,
      // while protected/incomplete user networks do.
      final customBridge = FakeContainerBridge()
        ..networkListResult = BridgeCommandResult(
          exitCode: 0,
          stdout:
              '[{"Name":"bridge","Id":"$bridgeId","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}}]',
          stderr: '',
        );
      final guarded = NetworkService(
        bridge: customBridge,
        containerService: ContainerService(bridge: customBridge),
        readProtection: (_) async => {
          (kind: 'network', identity: bridgeId): const ResourceProtection(
            builtin: true,
            reasons: {'builtin'},
          ),
        },
      );
      final created = await guarded.createNetwork(name: 'user-net');
      await expectLater(
        guarded.deleteNetwork(
          'user-net',
          readProtection: (_) async => {
            (kind: 'network', identity: created.nativeId!):
                const ResourceProtection(incomplete: true),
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
      await expectLater(
        guarded.pruneNetworks(
          readProtection: (_) async => {
            (kind: 'network', identity: created.nativeId!):
                const ResourceProtection(retained: true),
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
      final okPrune = await guarded.pruneNetworks();
      expect(okPrune.deletedNetworks, ['user-net']);
    });

    test('deleteNetwork passes resolved nativeId for names and short IDs, falling back to validId when absent', () async {
      final namedId = 'a1b2c3d4e5f6${'0' * 52}';
      final shortId = 'deadbeef1234${'0' * 52}';
      final bridge = FakeContainerBridge()
        ..networkListResult = BridgeCommandResult(
          exitCode: 0,
          stdout:
              '[{"Name":"named-net","Id":"$namedId","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}},'
              '{"Name":"short-net","Id":"$shortId","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}},'
              '{"Name":"null-id-net","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}},'
              '{"Name":"empty-id-net","Id":"","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}}]',
          stderr: '',
        );
      final service = NetworkService(
        bridge: bridge,
        containerService: ContainerService(bridge: bridge),
      );

      await service.deleteNetwork('named-net');
      await service.deleteNetwork(shortId.substring(0, 12));
      await service.deleteNetwork('null-id-net');
      await service.deleteNetwork('empty-id-net');

      expect(bridge.deletedNetworks, [
        namedId,
        shortId,
        'null-id-net',
        'empty-id-net',
      ]);

      // Error message retains caller-supplied validId when delete returns not found.
      bridge.networkListResult = BridgeCommandResult(
        exitCode: 0,
        stdout:
            '[{"Name":"gone-net","Id":"$namedId","Scope":"local","Driver":"bridge","Labels":{},"IPAM":{"Config":[]}}]',
        stderr: '',
      );
      bridge.networkDeleteFailures[namedId] = 'Error: network not found';
      await expectLater(
        service.deleteNetwork('gone-net'),
        throwsA(
          isA<GcmException>()
              .having((e) => e.code, 'code', GcmErrorCode.notFound)
              .having(
                (e) => e.message,
                'message',
                'Network "gone-net" was not found.',
              ),
        ),
      );
    });
  });
}

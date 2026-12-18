import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/features/system/readiness_controller.dart';
import 'package:ghost_container_manager/mcp/tools/catalog_tools.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/prune_guard.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';
import 'package:ghost_container_manager/services/system_service.dart';

import 'container_service_test.dart' show snapshotPayload;

class _InventoryBridge extends FakeContainerBridge {
  _InventoryBridge() {
    statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"ID":"engine-wiring-1","DockerRootDir":"/engine/data"}',
      stderr: '',
    );
  }

  final Map<String, Map<String, Object?>> rawNetworks =
      <String, Map<String, Object?>>{};
  final Map<String, Map<String, Object?>> rawVolumes =
      <String, Map<String, Object?>>{};

  void addNetwork(
    String name, {
    required String id,
    Map<String, String> labels = const <String, String>{},
  }) {
    final row = <String, Object?>{
      'Name': name,
      'Id': id,
      'Driver': 'bridge',
      'Scope': 'local',
      'Labels': labels,
      'Containers': <String, Object?>{},
      'IPAM': <String, Object?>{'Config': <Object?>[]},
    };
    rawNetworks[name] = row;
    networkInspectResults[name] = BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode(<Object?>[row]),
      stderr: '',
    );
    networkListResult = BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode(rawNetworks.values.toList(growable: false)),
      stderr: '',
    );
  }

  void addVolume(
    String name, {
    Map<String, String> labels = const <String, String>{},
  }) {
    rawVolumes[name] = <String, Object?>{
      'Name': name,
      'Driver': 'local',
      'Scope': 'local',
      'Mountpoint': '/var/lib/docker/volumes/$name/_data',
      'CreatedAt': '2026-12-01T00:00:00Z',
      'Labels': labels,
      'Options': null,
    };
  }

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    if (arguments case ['network', 'ls', '--quiet', '--no-trunc']) {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: rawNetworks.values.map((r) => r['Id']).join('\n'),
        stderr: '',
      );
    }
    if (arguments case ['network', 'inspect', ...final ids]) {
      final matches = rawNetworks.values
          .where((r) => ids.contains(r['Id']) || ids.contains(r['Name']))
          .toList(growable: false);
      return BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode(matches),
        stderr: '',
      );
    }
    if (arguments case ['volume', 'ls', '--quiet']) {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: rawVolumes.keys.join('\n'),
        stderr: '',
      );
    }
    if (arguments case ['volume', 'inspect', ...final names]) {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode(<Object?>[
          for (final name in names) ?rawVolumes[name],
        ]),
        stderr: '',
      );
    }
    if (arguments case ['container', 'ls', '--all', '--quiet', '--no-trunc']) {
      final ids = containers
          .map((c) => c['dockerId'] ?? c['id'])
          .whereType<String>()
          .join('\n');
      return BridgeCommandResult(exitCode: 0, stdout: ids, stderr: '');
    }
    return super.cliRun(arguments, timeout: timeout);
  }

  @override
  Future<BridgeCommandResult> networkDelete(String id) async {
    rawNetworks.removeWhere((name, row) => name == id || row['Id'] == id);
    networkInspectResults.remove(id);
    networkListResult = BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode(rawNetworks.values.toList(growable: false)),
      stderr: '',
    );
    return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
  }

  @override
  Future<BridgeCommandResult> networkPrune({
    List<String> filters = const <String>[],
  }) async {
    final removed = rawNetworks.keys
        .where((n) => !const {'bridge', 'host', 'none'}.contains(n))
        .toList(growable: false);
    for (final name in removed) {
      rawNetworks.remove(name);
      networkInspectResults.remove(name);
    }
    networkListResult = BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode(rawNetworks.values.toList(growable: false)),
      stderr: '',
    );
    return BridgeCommandResult(
      exitCode: 0,
      stdout: removed.isEmpty
          ? 'Total reclaimed space: 0B\n'
          : 'Deleted Networks:\n${removed.join('\n')}\n',
      stderr: '',
    );
  }
}

void main() {
  test('NetworkService with real ProjectService.readResourceProtection allows unregistered ownershipUnverified networks and blocks referenced/incomplete/missing-engine', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-net-wiring-');
    addTearDown(() => temp.delete(recursive: true));
    final root = await temp.resolveSymbolicLinks();
    final bridge = _InventoryBridge();
    final registry = DirectoryRegistry(File('$root/registry.json'));
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final staticRefs = <String, List<String>?>{};
    final projects = ProjectService(
      cli: BridgeProjectCli(bridge),
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
      resourceDirectory: '$root/resources',
      readComposeNetworkReferences: (_, _, name) async =>
          staticRefs.containsKey(name) ? staticRefs[name] : const <String>[],
    );
    final readProtection = buildFailClosedProtectionReader(
      containerService: () => containers,
      projectService: () => projects,
    );
    final networks = NetworkService(
      bridge: bridge,
      containerService: containers,
      readProtection: readProtection,
    );

    final netId = 'a' * 64;
    bridge.addNetwork('fresh-net', id: netId);
    final rawProt = await projects.readResourceProtection('network');
    expect(rawProt[(kind: 'network', identity: netId)]?.reasons, {
      'ownershipUnverified',
    });
    await networks.deleteNetwork('fresh-net');
    expect(bridge.rawNetworks.containsKey('fresh-net'), isFalse);

    // Compose-referenced network is blocked in delete and prune.
    final refId = 'b' * 64;
    bridge.addNetwork('ref-net', id: refId);
    staticRefs['ref-net'] = <String>['shop/net'];
    await expectLater(
      networks.deleteNetwork('ref-net'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
    await expectLater(
      networks.pruneNetworks(),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Incomplete compose snapshot fails closed.
    staticRefs['ref-net'] = null;
    await expectLater(
      networks.deleteNetwork('ref-net'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Missing engine ID fails closed with runtimeUnavailable.
    staticRefs['ref-net'] = const <String>[];
    bridge.statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"DockerRootDir":"/engine/data"}',
      stderr: '',
    );
    await expectLater(
      networks.deleteNetwork('ref-net'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );
  });

  test('ImageService.pruneImages reads protection before serializeImageRetention to prevent AB-BA deadlock', () async {
    final bridge = _InventoryBridge();
    final images = ImageService(bridge: bridge);
    final gate = Completer<void>();
    final readerCalled = Completer<void>();
    final holder = images.serializeImageRetention(() => gate.future);

    final pruneFuture = images.pruneImages(
      readProtection: (kind) async {
        expect(kind, 'image');
        readerCalled.complete();
        return const <ResourceKey, ResourceProtection>{};
      },
    );

    // Must be reached while serializeImageRetention is still held.
    await readerCalled.future.timeout(const Duration(seconds: 2));
    gate.complete();
    await Future.wait(<Future<void>>[holder, pruneFuture]);
  });

  test('SystemService.pruneSystem & buildSystemPruneGuard block all= filter, protected resources, and missing services', () async {
    final bridge = _InventoryBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final mounts = MountService(containerService: containers, bridge: bridge);
    final networks = NetworkService(
      bridge: bridge,
      containerService: containers,
    );
    final system = SystemService(
      bridge: bridge,
      guardPrune: buildSystemPruneGuard(
        containerService: () => containers,
        imageService: () => images,
        mountService: () => mounts,
        networkService: () => networks,
        readProtection: (kind) async => const {},
        readProtectedContainerIds: () async => const <String>{},
      ),
    );

    await expectLater(
      system.pruneSystem(all: false, filters: const <String>['all=true']),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.invalidArgument,
        ),
      ),
    );
    await expectLater(
      system.pruneSystem(
        all: true,
        volumes: true,
        filters: const <String>['ALL=true'],
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.invalidArgument,
        ),
      ),
    );

    // Missing required service when readProtection != null fails closed.
    final missingMount = buildSystemPruneGuard(
      containerService: () => containers,
      imageService: () => images,
      networkService: () => networks,
      readProtection: (_) async => const {},
    );
    await expectLater(
      missingMount(all: false, volumes: true),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Protected anonymous volume blocks volumes: true.
    final anonName = 'c' * 64;
    bridge.addVolume(
      anonName,
      labels: const <String, String>{'com.docker.volume.anonymous': ''},
    );
    final guardedVol = buildSystemPruneGuard(
      containerService: () => containers,
      imageService: () => images,
      mountService: () => mounts,
      networkService: () => networks,
      readProtection: (kind) async => kind == 'volume'
          ? <ResourceKey, ResourceProtection>{
              (kind: 'volume', identity: anonName): const ResourceProtection(
                retained: true,
                reasons: <String>{'longTermRetention'},
              ),
            }
          : const {},
    );
    await expectLater(
      guardedVol(all: false, volumes: true),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Kept image blocks system prune when all: true.
    final digest = 'sha256:${'d' * 64}';
    bridge.images = <Map<String, Object?>>[
      <String, Object?>{'reference': 'app:1', 'digest': digest},
    ];
    final guardedImg = buildSystemPruneGuard(
      containerService: () => containers,
      imageService: () => images,
      mountService: () => mounts,
      networkService: () => networks,
      readProtection: (kind) async => kind == 'image'
          ? <ResourceKey, ResourceProtection>{
              (kind: 'image', identity: digest): const ResourceProtection(
                retained: true,
                reasons: <String>{'keep'},
              ),
            }
          : const {},
    );
    await expectLater(
      guardedImg(all: true, volumes: false),
      throwsA(isA<ImageDeletionBlocked>()),
    );
    // Clean system prune passes when nothing is protected.
    await system.pruneSystem(all: false, volumes: false);
  });

  test('buildBusinessToolRegistry enforces fail-closed protection on standalone unguarded services', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-mcp-wiring-');
    addTearDown(() => temp.delete(recursive: true));
    final root = await temp.resolveSymbolicLinks();
    final bridge = _InventoryBridge();
    final registry = DirectoryRegistry(File('$root/registry.json'));
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final mounts = MountService(containerService: containers, bridge: bridge);
    final networks = NetworkService(
      bridge: bridge,
      containerService: containers,
    );
    final system = SystemService(bridge: bridge);
    final projects = ProjectService(
      cli: BridgeProjectCli(bridge),
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
      resourceDirectory: '$root/resources',
      readComposeNetworkReferences: (_, _, name) async =>
          name == 'locked-net' ? const <String>['svc/net'] : const <String>[],
    );
    bridge.addNetwork('locked-net', id: 'e' * 64);

    final tools = buildBusinessToolRegistry(
      systemService: system,
      containerService: containers,
      imageService: images,
      mountService: mounts,
      networkService: networks,
      projectService: projects,
    );

    final extra = RequestHandlerExtra(
      signal: BasicAbortController().signal,
      requestId: 1,
      sendNotification: (notification, {relatedTask}) async {},
      sendRequest: <T extends BaseResultData>(
        request,
        resultFactory,
        options,
      ) => throw UnimplementedError(),
    );
    for (final call in <({String name, Map<String, Object?> args})>[
      (name: 'network_delete', args: <String, Object?>{'id': 'locked-net'}),
      (name: 'network_prune', args: const <String, Object?>{}),
      (
        name: 'system_prune',
        args: const <String, Object?>{'all': false, 'volumes': false},
      ),
    ]) {
      final result = await tools.tools[call.name]!.callback(call.args, extra);
      expect(result.isError, isTrue, reason: '${call.name} should fail');
      expect(
        (result.structuredContent!['error']! as Map)['code'],
        'CONFLICT',
        reason: '${call.name} should return CONFLICT',
      );
    }

    // container_prune blocks stopped Compose-managed container when wired.
    bridge.containers = <Map<String, Object?>>[
      snapshotPayload(
        id: 'svc-web',
        status: 'stopped',
        labels: const <String, String>{'com.docker.compose.project': 'shop'},
      ),
    ];
    final cPrune = await tools.tools['container_prune']!.callback(
      const <String, Object?>{},
      extra,
    );
    expect(cPrune.isError, isTrue);
    expect((cPrune.structuredContent!['error']! as Map)['code'], 'CONFLICT');

    // Missing engine ID causes image_prune to fail closed with RUNTIME_UNAVAILABLE.
    bridge.statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"DockerRootDir":"/engine/data"}',
      stderr: '',
    );
    final iPrune = await tools.tools['image_prune']!.callback(
      const <String, Object?>{'all': false},
      extra,
    );
    expect(iPrune.isError, isTrue);
    expect(
      (iPrune.structuredContent!['error']! as Map)['code'],
      'RUNTIME_UNAVAILABLE',
    );
  });

  test('ReadinessController treats exit-0 docker info with ServerErrors as serviceNotRunning', () async {
    final bridge = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ID":"e1","ServerErrors":["Cannot connect to the Docker daemon"]}',
        stderr: '',
      );
    final controller = ReadinessController(
      systemService: SystemService(bridge: bridge),
      bridge: bridge,
    );
    addTearDown(controller.dispose);
    await controller.refresh();
    expect(controller.readiness?.level, ReadinessLevel.serviceNotRunning);
    expect(controller.statusData, isNull);
    expect(controller.lastError, isNull);
  });
}

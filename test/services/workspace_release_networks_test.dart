import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';

import 'project_service_test.dart' show FakeProjectCli;
import 'container_service_test.dart' show snapshotPayload;

class NetworkBridge extends FakeContainerBridge {
  final networkId = List.filled(64, 'a').join();
  final attachments = <String, Object?>{};
  var present = true;
  String? replacementId;
  var failAfterRemoval = false;
  final removals = <String>[];

  NetworkBridge() {
    statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"ID":"fixture"}',
      stderr: '',
    );
  }
  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    if (arguments.length >= 2 &&
        arguments[0] == 'network' &&
        arguments[1] == 'ls') {
      final liveId = present ? networkId : replacementId;
      return BridgeCommandResult(
        exitCode: 0,
        stdout: liveId == null ? '' : '$liveId\n',
        stderr: '',
      );
    }
    if (arguments.length >= 2 &&
        arguments[0] == 'network' &&
        arguments[1] == 'inspect') {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode([
          {
            'Id': present ? networkId : replacementId,
            'Name': 'fixture_default',
            'Scope': 'local',
            'Labels': {
              'com.docker.compose.project': 'fixture',
              'com.docker.compose.network': 'default',
            },
            'Containers': attachments,
          },
        ]),
        stderr: '',
      );
    }
    if (arguments case ['network', 'rm', final String id]) {
      removals.add(id);
      present = false;
      if (failAfterRemoval) throw const SocketException('lost response');
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    }
    return super.cliRun(arguments, timeout: timeout);
  }
}

void main() {
  test('network is retained when its registered member is protected', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-network-release-');
    addTearDown(() => temp.delete(recursive: true));
    final path = await temp.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    final bridge = NetworkBridge();
    final member = List.filled(64, 'b').join();
    bridge.attachments[member] = <String, Object?>{};
    final payload = snapshotPayload(
      id: 'fixture-app-1',
      status: 'stopped',
      ip: null,
      labels: {
        'com.docker.compose.project': 'fixture',
        'com.docker.compose.service': 'app',
      },
    );
    (payload['configuration'] as Map<String, Object?>)['docker'] = {
      'Id': member,
      'State': {
        'Status': 'exited',
        'Running': false,
        'FinishedAt': '2026-01-01T00:00:00Z',
      },
      'HostConfig': {'AutoRemove': false},
      'NetworkSettings': {
        'Networks': {
          'fixture_default': {'NetworkID': bridge.networkId},
        },
      },
    };
    bridge.containers.add(payload);
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final cli = FakeProjectCli()..onRun = (args) => bridge.cliRun(args);
    final service = ProjectService(
      cli: cli,
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
      resourceDirectory: '$path/resources',
    );
    await registry.registerContainers(path, [member]);
    await registry.register(path, 'compose-network:${bridge.networkId}');
    final report = await service.previewDirectoryCleanup(
      path: path,
      mode: CleanupPreviewMode.workspace,
    );
    expect(
      report['retained'],
      contains(
        allOf(
          containsPair('id', bridge.networkId),
          containsPair('reason', 'dependentProtected'),
        ),
      ),
    );
  });

  test('network with unverified attachment is retained', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-network-release-');
    addTearDown(() => temp.delete(recursive: true));
    final path = await temp.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    final bridge = NetworkBridge();
    bridge.attachments[List.filled(64, 'b').join()] = <String, Object?>{};
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final cli = FakeProjectCli()..onRun = (args) => bridge.cliRun(args);
    final service = ProjectService(
      cli: cli,
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
      resourceDirectory: '$path/resources',
    );
    await registry.register(path, 'compose-network:${bridge.networkId}');
    final report = await service.previewDirectoryCleanup(
      path: path,
      mode: CleanupPreviewMode.workspace,
    );
    expect(
      report['confirmationRequired'],
      isNot(contains(containsPair('id', bridge.networkId))),
    );
    expect(
      report['retained'],
      contains(
        allOf(
          containsPair('id', bridge.networkId),
          containsPair('reason', 'attachmentsUnverified'),
        ),
      ),
    );
  });

  test('registered dedicated Compose network is offered for release', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-network-release-');
    addTearDown(() => temp.delete(recursive: true));
    final path = await temp.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    final bridge = NetworkBridge();
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final cli = FakeProjectCli()..onRun = (args) => bridge.cliRun(args);
    final service = ProjectService(
      cli: cli,
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
      resourceDirectory: '$path/resources',
      readComposeNetworkReferences: (_, _, _) async => const [],
    );
    await registry.register(path, 'compose-network:${bridge.networkId}');
    final report = await service.previewDirectoryCleanup(
      path: path,
      mode: CleanupPreviewMode.workspace,
    );
    expect(
      report['confirmationRequired'],
      contains(
        allOf(
          containsPair('id', bridge.networkId),
          containsPair('action', 'removeNetwork'),
        ),
      ),
    );
  });

  test(
    'lost network removal response remains pending until readback',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'gcm-network-release-',
      );
      addTearDown(() => temp.delete(recursive: true));
      final path = await temp.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$path/registry.json'));
      final bridge = NetworkBridge()..failAfterRemoval = true;
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final cli = FakeProjectCli()..onRun = (args) => bridge.cliRun(args);
      final service = ProjectService(
        cli: cli,
        containerService: containers,
        imageService: ImageService(bridge: bridge),
        directoryRegistry: registry,
        resourceDirectory: '$path/resources',
        readComposeNetworkReferences: (_, _, _) async => const [],
      );
      final id = bridge.networkId;
      await registry.register(path, 'compose-network:$id');
      final plan = await service.planWorkspaceRelease(path: path);
      for (var refresh = 0; refresh < 2; refresh++) {
        final groups = await service.readResourceProtection('network');
        expect(
          groups[(kind: 'network', identity: id)]?.group,
          ResourceProtectionGroup.reclaimable,
        );
        expect(bridge.removals, isEmpty);
      }
      final result = await service.executeProjectCleanup(
        path: path,
        planId: plan['planId'] as String,
        approved: [id],
      );
      expect(result['pending'], [id]);
      expect(bridge.removals, [id]);
      final record = (await service.retainedCleanupRecords(path)).single;
      final report = await service.observeRetainedCleanupRecord(record);
      expect(report['observation'], 'absent');
      final replacement = bridge.replacementId = List.filled(64, 'c').join();
      await registry.register(path, 'compose-network:$replacement');
      await service.startInventory();
      expect(
        service.startupInventory.records,
        contains(
          allOf(
            containsPair('kind', 'networkDeletion'),
            containsPair('id', id),
            containsPair('status', 'alreadyAbsent'),
          ),
        ),
      );
      expect(await registry.query(path), ['compose-network:$replacement']);
      expect(bridge.removals, [id]);
    },
  );

  test('stopped container with empty NetworkID does not cause attachmentsUnverified', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-network-stopped-');
    addTearDown(() => temp.delete(recursive: true));
    final path = await temp.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    final bridge = NetworkBridge();
    final stoppedId = List.filled(64, 'd').join();
    final payload = snapshotPayload(
      id: 'unrelated-stopped-1',
      status: 'stopped',
      ip: null,
    );
    (payload['configuration'] as Map<String, Object?>)['docker'] = {
      'Id': stoppedId,
      'State': {'Status': 'exited', 'Running': false},
      'HostConfig': {'AutoRemove': false},
      'NetworkSettings': {
        'Networks': {
          'bridge': {'NetworkID': ''},
        },
      },
    };
    bridge.containers.add(payload);
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final cli = FakeProjectCli()..onRun = (args) => bridge.cliRun(args);
    final service = ProjectService(
      cli: cli,
      containerService: containers,
      imageService: images,
      directoryRegistry: registry,
      resourceDirectory: '$path/resources',
      readComposeNetworkReferences: (_, _, _) async => const [],
    );
    await registry.register(path, 'compose-network:${bridge.networkId}');
    final report = await service.previewDirectoryCleanup(
      path: path,
      mode: CleanupPreviewMode.workspace,
    );
    expect(
      report['confirmationRequired'],
      contains(containsPair('id', bridge.networkId)),
    );
    expect(
      report['retained'],
      isNot(contains(containsPair('reason', 'attachmentsUnverified'))),
    );
  });
}

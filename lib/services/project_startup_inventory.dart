part of 'project_service.dart';

typedef ProjectStartupInventory = ({
  String status,
  List<Map<String, Object?>> records,
});

extension _ProjectStartupInventory on ProjectService {
  Future<void> _runStartupInventory(KubernetesService? kubernetes) async {
    _startupInventory = (status: 'running', records: const []);
    final records = <Map<String, Object?>>[];
    var incomplete = false;
    Future<void> collect(String kind, Future<void> Function() read) async {
      try {
        await read();
      } on Object {
        incomplete = true;
        records.add({
          'kind': kind,
          'status': 'unavailable',
          'reason': 'readbackUnavailable',
        });
      }
    }

    await collect('imageDeletion', () async {
      records.addAll([
        for (final row
            in await _imageService.reconcilePendingHistoryDeletions())
          {...row, 'kind': 'imageDeletion'},
      ]);
    });
    await collect('registry', () async {
      final registered = await directoryRegistry.startupInventoryRecords();
      Future<List<ContainerSnapshotInfo>>? runtimeInventory;
      Future<List<ContainerSnapshotInfo>> readRuntime() =>
          runtimeInventory ??= _containerService.readRuntimeContainers();
      Future<String?>? engineId;
      Future<String?> readEngineId() =>
          engineId ??= _containerService.readEngineId();
      for (final row in registered.cleanup) {
        final kind = switch (row.workspaceKind) {
          'image' => 'imageDeletion',
          'network' => 'networkDeletion',
          'kubernetes' => 'kubernetesDeletion',
          'volume' => 'volumeDeletion',
          _ => 'containerDeletion',
        };
        await collect(kind, () async {
          final observed = await _cleanup.reconcileRetainedCleanup(
            directoryRegistry,
            row,
            readInventory: readRuntime,
            readEngineId: readEngineId,
            kubernetes: kubernetes,
          );
          records.add({...observed, 'kind': kind});
        });
      }
      for (final intent in registered.intents) {
        records.add(await _observeCreationIntent(intent, readRuntime));
      }
      if (registered.tests.isNotEmpty) {
        if (kubernetes == null) {
          incomplete = true;
          records.add({
            'kind': 'kubernetesTest',
            'status': 'unavailable',
            'reason': 'capabilityUnavailable',
          });
        } else {
          records.addAll(
            await kubernetes.observeStartupTests(
              directoryRegistry,
              registered.tests,
            ),
          );
        }
      }

      for (final path in registered.paths) {
        await collect('directory', () async {
          final exists =
              await FileSystemEntity.type(path) ==
              FileSystemEntityType.directory;
          final status = exists
              ? await directoryRegistry.cleanupDirectoryStatus(
                  path,
                  await directoryRegistry.directoryIdentity(path),
                )
              : 'missing';
          records.add({'kind': 'directory', 'path': path, 'status': status});
        });
      }
    });

    await collect('imageHistory', () async {
      records.addAll(await _cleanup.startupImageHistory(directoryRegistry));
    });

    _startupInventory = (
      status:
          incomplete ||
              records.any(
                (row) =>
                    row['status'] == 'unavailable' ||
                    row['observation'] == 'unavailable' ||
                    row['progress'] == 'unavailable' ||
                    row['reason'] == 'engineIdentityUnverified' ||
                    row['reason'] == 'engineChanged' ||
                    row['kind'] == 'imageDeletion' &&
                        row['reason'] == 'readbackUnavailable',
              )
          ? 'partial'
          : 'complete',
      records: List.unmodifiable(
        records.map(Map<String, Object?>.unmodifiable),
      ),
    );
  }

  Future<Map<String, Object?>> _observeCreationIntent(
    CreationIntent intent,
    Future<List<ContainerSnapshotInfo>> Function() readRuntime,
  ) async {
    final id = intent.containerId;
    String? observedId;
    String observation;
    try {
      if (id == null) {
        final matches = await _containerService.readRuntimeContainers(
          labels: [
            '${ContainerRuntimeIdentityService.operationLabel}=${intent.operationId}',
          ],
        );
        final live = matches.singleOrNull;
        final verified =
            live != null &&
            _matchesIntent(live, intent) &&
            live.dockerId != null;
        observedId = verified ? live.dockerId : null;
        observation = verified
            ? 'present'
            : matches.isEmpty
            ? 'submissionUnverified'
            : 'identityUnverified';
      } else {
        final live = await _containerService.inspectForCleanup(
          id,
          readInventory: readRuntime,
        );
        observation = switch (live) {
          null => 'absent',
          _ when live.dockerId == id && _matchesIntent(live, intent) =>
            'present',
          _ => 'identityChanged',
        };
      }
    } on Object {
      observation = 'unavailable';
    }
    return {
      ...intent.toJson(),
      'kind': 'containerCreation',
      'path': intent.directory,
      'reference': intent.runtimeName,
      'observedIdentity': ?observedId,
      'status': observation,
    };
  }

  static bool _matchesIntent(
    ContainerSnapshotInfo container,
    CreationIntent intent,
  ) =>
      container.id == intent.runtimeName &&
      container.labels[ContainerRuntimeIdentityService.productLabel] ==
          'true' &&
      container.labels[ContainerRuntimeIdentityService.operationLabel] ==
          intent.operationId;
}

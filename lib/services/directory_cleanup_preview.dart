part of 'project_cleanup.dart';

extension DirectoryCleanupInventory on ProjectCleanup {
  Future<void> appendDockerCleanupPreview(
    DirectoryRegistry registry,
    String path,
    CleanupPreviewMode mode, {
    required String? directoryIdentity,
    required bool directoryMissing,
    required List<Map<String, Object?>> retained,
    required List<Map<String, Object?>> unavailable,
    required List<Map<String, Object?>> unassociated,
  }) => _serial(() async {
    final Map<String, String> owners;
    final Map<String, String> protections;
    final List<RetainedContainer> registered;
    final List<_Resource> legacy;
    final List<CreationIntent> intents;
    try {
      owners = await registry.containerOwners();
      protections = await registry.containerRegistrationProtections(
        path,
        directoryIdentity,
        missing: directoryMissing,
      );
      registered = await registry.retainedContainerRegistrations(path);
      intents = await registry.pendingIntents();
      legacy = await _all();
    } on Object {
      unavailable.add(_previewIssue('登记', 'registrationUnavailable'));
      return;
    }
    final List<ContainerSnapshotInfo> containers;
    try {
      containers = await _containers.readRuntimeContainers();
      final identities = containers.map((container) => container.dockerId);
      if (identities.any((id) => id == null) ||
          identities.toSet().length != containers.length) {
        throw const FormatException('Invalid Docker container inventory');
      }
    } on Object {
      unavailable.add(_previewIssue('容器清单', 'inventoryIncomplete'));
      for (final entry in owners.entries.where(
        (entry) => entry.value == path,
      )) {
        retained.add({
          ..._previewIssue(entry.key, 'inventoryIncomplete'),
          'kind': 'container',
          'identity': entry.key,
          'path': path,
        });
      }
      return;
    }
    final liveIds = containers.map((container) => container.dockerId).toSet();
    final registeredById = {for (final row in registered) row.id: row};
    final lifecyclePending = intents.any((intent) => intent.directory == path);
    for (final container in containers) {
      final id = container.dockerId!;
      final owner = owners[id];
      if (owner != null && owner != path) continue;
      final row = registeredById[id];
      final compose = container.labels['com.docker.compose.project'];
      final dependentIds = [
        for (final record in registered)
          if (record.dependsOn.contains(id)) record.id,
      ];
      final reasons = <String>[
        if (owner == null) 'unassociated',
        ?protections[id],
        if (owner == path && lifecyclePending) 'operationPending',
        if (row != null)
          ...ProjectCleanup._directoryProtection(
            container,
            row,
            registered,
            legacy,
          )
        else if (owner == path)
          mode == CleanupPreviewMode.history
              ? 'historyNotProved'
              : 'exclusiveUseUnknown',
      ];
      if (reasons.isEmpty) reasons.add('historyNotProved');
      final item = <String, Object?>{
        'id': id,
        'identity': id,
        'kind': 'container',
        'reference': container.id,
        'path': ?owner,
        'composeProject': ?compose,
        'state': container.state.wireName,
        'reason': reasons.first,
        'reasons': reasons,
        'references': [
          if (container.image.isNotEmpty) container.image,
          ...dependentIds,
        ],
        'dataEffect': '移除容器可写层时保留卷和宿主挂载数据',
        'action': 'retain',
      };
      (owner == null ? unassociated : retained).add(item);
    }
    for (final entry in owners.entries) {
      if (entry.value != path || liveIds.contains(entry.key)) continue;
      final row = registeredById[entry.key];
      final replaced =
          row != null && containers.any((live) => live.id == row.name);
      retained.add({
        ..._previewIssue(
          row?.name ?? entry.key,
          replaced ? 'identityChanged' : 'missing',
        ),
        'reasons': [
          replaced ? 'identityChanged' : 'missing',
          ?protections[entry.key],
        ],
        'kind': 'container',
        'identity': entry.key,
        'path': path,
      });
    }
    for (final intent in intents.where((intent) => intent.directory == path)) {
      retained.add({
        ..._previewIssue(intent.runtimeName, 'operationPending'),
        'kind': 'creationIntent',
        'identity': intent.operationId,
        'path': path,
        'phase': intent.phase.name,
      });
    }
    final imageReferences = <String, Set<String>>{};
    final volumeReferences = <String, Set<String>>{};
    for (final container in containers) {
      final raw = container.rawConfiguration['docker'];
      if (raw is! Map) continue;
      final id = container.dockerId!;
      if (raw['Image'] case final String imageId) {
        imageReferences.putIfAbsent(imageId, () => {}).add(id);
      }
      if (raw['Mounts'] case final List mounts) {
        for (final mount in mounts) {
          if (mount case {'Type': 'volume', 'Name': final String volume}) {
            volumeReferences.putIfAbsent(volume, () => {}).add(id);
          }
        }
      }
    }
    try {
      for (final image in await _images.listImages()) {
        final references = imageReferences[image.digest] ?? const <String>{};
        final records = legacy.where(
          (record) => record.kind == 'image' && record.identity == image.digest,
        );
        final inScope = references.any((id) => owners[id] == path);
        if (!inScope &&
            (records.isNotEmpty || references.any(owners.containsKey))) {
          continue;
        }
        final reasons = [
          if (records.any((row) => row.data['keep'] == true)) 'keep',
          if (references.isNotEmpty) 'dependency',
          if (image.digest == null) 'identityUnknown',
          if (records.isEmpty)
            'unassociated'
          else
            'directoryOwnershipUnverified',
        ];
        (inScope ? retained : unassociated).add({
          ..._previewIssue(image.reference, reasons.first),
          'kind': 'image',
          'identity': ?image.digest,
          'reasons': reasons,
          'references': references.toList()..sort(),
        });
      }
    } on Object {
      unavailable.add(_previewIssue('镜像清单', 'inventoryIncomplete'));
    }
    if (mode != CleanupPreviewMode.history) {
      for (final entry in volumeReferences.entries) {
        if (!entry.value.any((id) => owners[id] == path)) continue;
        retained.add({
          ..._previewIssue(entry.key, 'persistentData'),
          'kind': 'volume',
          'identity': entry.key,
          'references': entry.value.toList()..sort(),
          'reasons': ['persistentData', 'exclusiveUseUnknown'],
          'dataEffect': mode == CleanupPreviewMode.deep
              ? '卷数据可能永久丢失；独占性、快照与恢复能力尚未证实'
              : '运行环境结束后仍保留卷数据',
        });
      }
    }
  });
}

Map<String, Object?> _previewIssue(String reference, String reason) => {
  'source': 'docker',
  'reference': reference,
  'reason': reason,
  'reasons': [reason],
  'action': 'retain',
};

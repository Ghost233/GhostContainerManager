part of 'project_cleanup.dart';

typedef ReadWorkspaceVolumeReferences = Future<List<String>?> Function(
  String path,
  String project,
  String role,
  String volume,
);
typedef VerifyWorkspaceVolumeSource = Future<bool> Function(
  String path,
  ComposeProjectInput source,
  String service,
  String role,
  String volume,
  String destination,
);

extension DockerDeepCleanup on ProjectCleanup {
  /// Records mounts observed during B and identifies volumes created by GCM.
  Future<List<Map<String, Object?>>> inspectWorkspaceReleaseVolumes(
    DirectoryRegistry registry,
    String path,
    ContainerSnapshotInfo live, {
    String? expectedEngineId,
  }) async {
    try {
      final run = _runWorkspaceDocker;
      final project = live.labels[_workspaceComposeProject];
      final service = live.labels[_workspaceComposeService];
      final source = (await registry.composeSources(path))[live.dockerId];
      if (run == null ||
          source == null ||
          project == null ||
          source.projectName != project ||
          service == null ||
          !await _matchesReleaseSource(live, source, path)) {
        return [];
      }
      final engine = await _containers.readEngineId();
      if (engine == null ||
          (expectedEngineId != null && engine != expectedEngineId)) {
        return [];
      }
      final registrations = await registry.query(path);
      final mounts = dockerVolumeMounts(live.rawConfiguration['docker']);
      final observed = <Map<String, Object?>>[];
      for (final mount in mounts) {
        final fact = {
          'reference': mount.name,
          'destination': mount.destination,
        };
        observed.add(fact);
        if (!registrations.any(
          (item) =>
              item.startsWith('compose-volume:') &&
              item.endsWith(':${mount.name}'),
        )) {
          continue;
        }
        final row = await inspectDockerVolume(run, mount.name);
        final identity = dockerVolumeIdentity(row, engine);
        final labels = row['Labels'];
        if (identity == null ||
            !registrations.contains('compose-volume:$identity:${mount.name}') ||
            row['Mountpoint'] != mount.source ||
            labels is! Map ||
            labels[_workspaceComposeProject] != project ||
            labels[composeVolumeRole] is! String) {
          continue;
        }
        final role = labels[composeVolumeRole] as String;
        if (await _verifyWorkspaceVolumeSource?.call(
              path,
              source,
              service,
              role,
              mount.name,
              mount.destination,
            ) !=
            true) {
          continue;
        }
        fact.addAll({
          'identity': identity,
          'composeProject': project,
          'composeVolumeRole': role,
        });
      }
      return await _containers.readEngineId() == engine ? observed : [];
    } on Object {
      return [];
    }
  }

  Future<KubernetesWorkspaceReleaseReport> assessDockerDeepCleanup(
    DirectoryRegistry registry,
    String path, {
    String? executingPlan,
  }) => _assessDockerDeepCleanup(registry, path, executingPlan: executingPlan);

  Future<KubernetesWorkspaceReleaseReport> _assessDockerDeepCleanup(
    DirectoryRegistry registry,
    String path, {
    String? executingPlan,
    _ObservedDockerVolumes? observed,
  }) async {
    final candidates = <Map<String, Object?>>[];
    final retained = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[];
    final report = (
      candidates: candidates,
      retained: retained,
      unavailable: unavailable,
      unassociated: <Map<String, Object?>>[],
    );
    try {
      final registrations = <String, String>{};
      for (final resource in await registry.query(path)) {
        if (!resource.startsWith('compose-volume:')) continue;
        final parts = resource.split(':');
        if (parts.length != 3 ||
            !_isWorkspaceId(parts[1]) ||
            !dockerVolumeName.hasMatch(parts[2])) {
          throw const FormatException('Docker volume registration invalid');
        }
        registrations[parts[1]] = parts[2];
      }
      final run = _runWorkspaceDocker;
      final engine = observed?.engine ?? await _containers.readEngineId();
      final directoryIdentity = await registry.directoryIdentity(path);
      final records = await registry.retainedCleanupRecords(path);
      final historicalMounts = <String, Set<String>>{};
      for (final record in records) {
        if (record.workspaceKind != 'container' ||
            record.engineId != engine ||
            record.directoryIdentity != directoryIdentity ||
            (record.outcome.status != RetainedCleanupStatus.deleted &&
                record.outcome.status != RetainedCleanupStatus.alreadyAbsent)) {
          continue;
        }
        for (final mount in record.workspaceVolumes ?? const []) {
          if (mount['reference'] case final String name
              when dockerVolumeName.hasMatch(name)) {
            final destination = mount['destination'];
            historicalMounts
                .putIfAbsent(name, () => {})
                .add(
                  destination is String
                      ? '${record.reference} · $destination'
                      : record.reference,
                );
          }
        }
      }
      if (registrations.isEmpty && historicalMounts.isEmpty) return report;
      if (run == null || engine == null || directoryIdentity == null) {
        throw const FormatException('Docker volume scope unverified');
      }
      final names =
          observed?.rows.keys.toSet() ?? await readDockerVolumeNames(run);
      final references =
          observed?.references ?? await _dockerVolumeReferences(run);
      for (final entry in historicalMounts.entries) {
        if (registrations.containsValue(entry.key)) continue;
        retained.add({
          'kind': 'volume',
          'engine': 'docker',
          'reference': entry.key,
          'references': (references.volumes[entry.key] ?? const <String>{})
              .toList(),
          'previousMounts': entry.value.toList()..sort(),
          'snapshot': 'unknown',
          'recoverability': 'unknown',
          'action': 'retain',
          'reason': 'ownershipUnverified',
          'reasons': ['ownershipUnverified'],
        });
      }
      for (final entry in registrations.entries) {
        final identity = entry.key;
        final name = entry.value;
        if (!names.contains(name)) continue;
        final row = observed == null
            ? await inspectDockerVolume(run, name)
            : observed.rows[name];
        if (row == null) {
          throw const FormatException('Docker volume inspect incomplete');
        }
        final labels = row['Labels'];
        final project = labels is Map ? labels[_workspaceComposeProject] : null;
        final role = labels is Map ? labels[composeVolumeRole] : null;
        final id = 'docker:$identity';
        final historicalReferences = <String>{};
        var unresolvedRelease = false;
        for (final record in records) {
          if (record.directoryIdentity != directoryIdentity ||
              record.engineId != engine ||
              record.workspaceKind != 'container' ||
              record.workspaceVolumes?.any(
                    (volume) =>
                        volume['reference'] == name &&
                        volume['identity'] == identity &&
                        volume['composeProject'] == project &&
                        volume['composeVolumeRole'] == role,
                  ) !=
                  true) {
            continue;
          }
          if (record.outcome.status == RetainedCleanupStatus.deleted ||
              record.outcome.status == RetainedCleanupStatus.alreadyAbsent) {
            historicalReferences.add(record.id);
          } else if (record.outcome.status.needsReadback) {
            unresolvedRelease = true;
          }
        }
        final liveReferences = _volumeUsers(
          references,
          name,
          row['Mountpoint'],
        );
        final reasons = <String>[
          if (dockerVolumeIdentity(row, engine) != identity) 'identityChanged',
          if (project is! String ||
              project.isEmpty ||
              role is! String ||
              role.isEmpty)
            'ownershipUnverified',
          if (historicalReferences.isEmpty || unresolvedRelease)
            'workspaceReleaseUnverified',
          if (liveReferences.isNotEmpty) 'attachedContainer',
          if (_pausedWorkspaces[path]?.isNotEmpty == true) 'pausedThisRun',
          if (records.any(
            (record) =>
                record.id == id &&
                record.planId != executingPlan &&
                record.outcome.status.needsReadback,
          ))
            'deletePending',
        ];
        List<String>? staticReferences;
        if (reasons.isEmpty && project is String && role is String) {
          if (executingPlan == null &&
              Zone.current[#gcmHeldComposeProject] != project &&
              await registry.composeProjectBusy(project)) {
            reasons.add('operationPending');
          }
          staticReferences = await _readWorkspaceVolumeReferences?.call(
            path,
            project,
            role,
            name,
          );
          if (staticReferences == null) {
            reasons.add('composeVolumeInventoryIncomplete');
          } else if (staticReferences.isNotEmpty) {
            reasons.add('composeVolumeReference');
          }
        }
        final item = <String, Object?>{
          'id': id,
          'identity': identity,
          'kind': 'volume',
          'engine': 'docker',
          'engineId': engine,
          'path': path,
          'reference': name,
          'composeProject': project,
          'composeVolumeRole': role,
          'dependsOn': <String>[],
          'references': [...liveReferences, ...?staticReferences],
          'previousMounts': historicalMounts[name]?.toList()?..sort(),
          'dataEffect': '预计移除 Docker 管理的卷。底层数据和快照须独立核实。',
          'snapshot': 'unknown',
          'recoverability': 'unknown',
          'action': reasons.isEmpty ? 'removeVolume' : 'retain',
          'reason': reasons.firstOrNull ?? 'eligible',
          'reasons': reasons.isEmpty ? ['eligible'] : reasons,
        };
        (reasons.isEmpty ? candidates : retained).add(item);
      }
      if ((observed == null && await _containers.readEngineId() != engine) ||
          await registry.directoryIdentity(path) != directoryIdentity) {
        throw const FormatException('Docker volume scope changed');
      }
    } on Object {
      candidates.clear();
      unavailable.add({
        'engine': 'docker',
        'kind': 'volume',
        'reference': 'Docker 数据卷',
        'reason': 'dockerVolumeInventoryIncomplete',
        'action': 'retain',
      });
    }
    return report;
  }

  Future<RetainedCleanupOutcome> executeDockerDeepCleanup(
    DirectoryRegistry registry,
    String path,
    Map<String, Object?> candidate,
    Future<void> Function() beforeMutation, {
    bool Function()? approvalCurrent,
    String? executingPlan,
  }) async {
    RetainedCleanupOutcome skip(String reason) =>
        (status: RetainedCleanupStatus.skipped, reason: reason);
    RetainedCleanupOutcome pending(String reason) =>
        (status: RetainedCleanupStatus.pending, reason: reason);
    var submitted = false;
    try {
      final run = _runWorkspaceDocker;
      final name = candidate['reference'];
      final engine = candidate['engineId'];
      final identity = candidate['identity'];
      final project = candidate['composeProject'];
      final role = candidate['composeVolumeRole'];
      if (run == null ||
          name is! String ||
          !dockerVolumeName.hasMatch(name) ||
          engine is! String ||
          identity is! String ||
          !_isWorkspaceId(identity) ||
          project is! String ||
          role is! String ||
          candidate['path'] != path ||
          candidate['id'] != 'docker:$identity') {
        return skip('identityUnverified');
      }
      if (approvalCurrent?.call() == false) return skip('planExpired');
      if (await _containers.readEngineId() != engine) {
        return skip('engineChanged');
      }
      final directoryIdentity = await registry.directoryIdentity(path);
      if (directoryIdentity == null ||
          await registry.cleanupDirectoryStatus(path, directoryIdentity) !=
              'available') {
        return skip('ownerChanged');
      }
      final current = await assessDockerDeepCleanup(
        registry,
        path,
        executingPlan: executingPlan,
      );
      if (current.unavailable.isNotEmpty) {
        return skip('dockerVolumeInventoryIncomplete');
      }
      if (!current.candidates.any(
        (row) =>
            row['id'] == candidate['id'] &&
            row['engineId'] == engine &&
            row['composeProject'] == project &&
            row['composeVolumeRole'] == role,
      )) {
        if ((await observeDockerDeepCleanup(candidate))['observation'] ==
            'absent') {
          return (
            status: RetainedCleanupStatus.alreadyAbsent,
            reason: 'absenceVerified',
          );
        }
        final reason = current.retained
            .where((row) => row['id'] == candidate['id'])
            .firstOrNull?['reason'];
        return skip(reason is String ? reason : 'protectionChanged');
      }
      if (approvalCurrent?.call() == false) return skip('planExpired');
      await beforeMutation();
      final statics = await _readWorkspaceVolumeReferences?.call(
        path,
        project,
        role,
        name,
      );
      if (statics == null) return skip('composeVolumeInventoryIncomplete');
      if (statics.isNotEmpty) return skip('composeVolumeReference');
      final references = await _dockerVolumeReferences(run);
      if (_pausedWorkspaces[path]?.isNotEmpty == true) {
        return skip('pausedThisRun');
      }
      if ((await registry.cleanupPolicy(path)).longTermRetention) {
        return skip('longTermRetention');
      }
      if (await registry.directoryIdentity(path) != directoryIdentity) {
        return skip('ownerChanged');
      }
      if (await _containers.readEngineId() != engine) {
        return skip('engineChanged');
      }
      final volume = await readDockerVolume(run, name);
      if (await _containers.readEngineId() != engine) {
        return skip('engineChanged');
      }
      if (volume == null) {
        return (
          status: RetainedCleanupStatus.alreadyAbsent,
          reason: 'absenceVerified',
        );
      }
      if (dockerVolumeIdentity(volume, engine) != identity) {
        return skip('identityChanged');
      }
      if (_volumeUsers(references, name, volume['Mountpoint']).isNotEmpty) {
        return skip('attachedContainer');
      }
      if (approvalCurrent?.call() == false) return skip('planExpired');
      // Docker removes volumes by name. The daemon still enforces in-use
      // protection, but exposes no conditional delete by creation identity.
      submitted = true;
      final result = await run(['volume', 'rm', name]);
      final after = (await observeDockerDeepCleanup(candidate))['observation'];
      if (!result.ok || result.outputMayBeIncomplete) {
        return pending('submissionUnverified');
      }
      return switch (after) {
        'absent' => (
          status: RetainedCleanupStatus.deleted,
          reason: 'absenceVerified',
        ),
        'present' => pending('stillPresent'),
        'identityChanged' => pending('identityChanged'),
        _ => pending('readbackUnavailable'),
      };
    } on Object {
      return submitted
          ? pending('submissionUnverified')
          : skip('readbackUnavailable');
    }
  }

  Future<Map<String, Object?>> observeDockerDeepCleanup(
    Map<String, Object?> candidate,
  ) async {
    var observation = 'unavailable';
    try {
      final run = _runWorkspaceDocker;
      final engine = candidate['engineId'];
      final name = candidate['reference'];
      final identity = candidate['identity'];
      if (run != null &&
          engine is String &&
          name is String &&
          dockerVolumeName.hasMatch(name) &&
          identity is String &&
          _isWorkspaceId(identity) &&
          await _containers.readEngineId() == engine) {
        final row = await readDockerVolume(run, name);
        if (await _containers.readEngineId() == engine) {
          observation = switch (row) {
            null => 'absent',
            _ when dockerVolumeIdentity(row, engine) == identity => 'present',
            _ => 'identityChanged',
          };
        }
      }
    } on Object {
      // A failed inventory cannot establish absence.
    }
    return {
      'observation': observation,
      'volume': observation,
      'data': 'unknown',
      'snapshot': 'unknown',
    };
  }
}

typedef _DockerMountReferences = ({
  Map<String, Set<String>> volumes,
  Map<String, Set<String>> binds,
});

typedef _ObservedDockerVolumes = ({
  String engine,
  Map<String, Map<String, dynamic>?> rows,
  _DockerMountReferences references,
});

Set<String> _volumeUsers(
  _DockerMountReferences references,
  String name,
  Object? mountpoint,
) {
  return {
    ...?references.volumes[name],
    if (mountpoint is String && mountpoint.startsWith('/'))
      for (final binding in references.binds.entries)
        if (_withinVolumePath(binding.key, mountpoint) ||
            _withinVolumePath(mountpoint, binding.key))
          ...binding.value,
  };
}

bool _withinVolumePath(String root, String path) =>
    path == root || path.startsWith(root.endsWith('/') ? root : '$root/');

Future<_DockerMountReferences> _dockerVolumeReferences(
  Future<BridgeCommandResult> Function(List<String>) run,
) async {
  final list = await run(['container', 'ls', '--all', '--quiet', '--no-trunc']);
  if (!list.ok || list.outputMayBeIncomplete) {
    throw const FormatException('Docker container list incomplete');
  }
  final ids = list.stdout
      .split(RegExp(r'\s+'))
      .where((id) => id.isNotEmpty)
      .toList();
  if (ids.any((id) => !_isWorkspaceId(id)) ||
      ids.toSet().length != ids.length) {
    throw const FormatException('Docker container identity incomplete');
  }
  final references = <String, Set<String>>{};
  final binds = <String, Set<String>>{};
  for (var start = 0; start < ids.length; start += 100) {
    final batch = ids.skip(start).take(100).toSet();
    final result = await run([
      'container',
      'inspect',
      '--format',
      '{"Id":{{json (index . "Id")}},"Mounts":{{json (index . "Mounts")}}}',
      ...batch,
    ]);
    if (!result.ok || result.outputMayBeIncomplete) {
      throw const FormatException('Docker container inspect incomplete');
    }
    final lines = const LineSplitter().convert(result.stdout);
    if (lines.length != batch.length) {
      throw const FormatException('Docker container inspect shape');
    }
    for (final line in lines) {
      final item = jsonDecode(line);
      if (item is! Map || !batch.remove(item['Id'])) {
        throw const FormatException(
          'Docker container inspect identity mismatch',
        );
      }
      final id = item['Id'] as String;
      for (final mount in dockerVolumeMounts(item)) {
        references.putIfAbsent(mount.name, () => {}).add(id);
      }
      for (final mount in item['Mounts'] as List) {
        if (mount is Map && mount['Type'] == 'bind') {
          final source = mount['Source'];
          if (source is! String || !source.startsWith('/')) {
            throw const FormatException('Docker bind mount incomplete');
          }
          binds.putIfAbsent(source, () => {}).add(id);
        }
      }
    }
  }
  return (volumes: references, binds: binds);
}

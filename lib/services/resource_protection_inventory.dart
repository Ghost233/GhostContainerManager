part of 'project_cleanup.dart';

extension ResourceProtectionInventory on ProjectCleanup {
  /// Observes protection without issuing, expiring or replacing approvals.
  Future<Map<ResourceKey, ResourceProtection>> readResourceProtection(
    DirectoryRegistry registry,
    String kind,
    KubernetesService? kubernetes, {
    bool failClosed = false,
  }) async {
    final engine = await _containers.readEngineId();
    if (engine == null) {
      if (failClosed) {
        throw const GcmException(
          GcmErrorCode.runtimeUnavailable,
          'Unable to verify Docker engine identity before checking resource protection.',
          hint: 'Check Docker connection and retry.',
        );
      }
      return {};
    }
    final paths = await registry.registeredDirectories();
    final registered = <String, List<String>>{};
    final retained = <String>{};
    for (final path in paths) {
      if (!await Directory(path).exists()) continue;
      if (kind != 'image') {
        registered[path] = await registry.query(path);
      }
      if ((await registry.cleanupPolicy(path)).longTermRetention) {
        retained.add(path);
      }
    }
    final owners = await registry.containerOwners();
    final pendingDirectories = {
      for (final intent in await registry.pendingIntents()) intent.directory,
    };
    final pendingCleanup = {
      for (final record in await registry.retainedCleanupRecords())
        if (record.engineId == engine && record.outcome.status.needsReadback)
          record.id,
    };
    final observations = kind == 'image'
        ? await _imageEvidence(registry, kubernetes, owners, engine)
        : await _storageEvidence(registry, kind, registered, owners, engine);
    if (await _containers.readEngineId() != engine) {
      throw const GcmException(GcmErrorCode.conflict, 'Docker 引擎身份已变化，请重试。');
    }
    for (final entry in observations.entries) {
      if (entry.value.paths.any(pendingDirectories.contains)) {
        entry.value.reasons.add('operationPending');
      }
      if (kind != 'image' &&
          pendingCleanup.contains(
            kind == 'volume' ? 'docker:${entry.key}' : entry.key,
          )) {
        entry.value.reasons.add('deletePending');
      }
    }
    return {
      for (final entry in observations.entries)
        (kind: kind, identity: entry.key): entry.value.protection(retained),
    };
  }

  Future<Map<String, _ResourceEvidence>> _imageEvidence(
    DirectoryRegistry registry,
    KubernetesService? kubernetes,
    Map<String, String> owners,
    String engine,
  ) async {
    final images = await _images.listImages();
    final records = await _serial(_all);
    final pendingDeletes = <String>{
      for (final row
          in _images.deletionAudit
                  ?.query(
                    result: ImageDeletionResult.pending.name,
                    includeEngineId: true,
                    limit: -1,
                    offset: 0,
                  )
                  .entries ??
              const <Map<String, Object?>>[])
        if ((row['engineId'], row['imageId'])
            case (final String recorded, final String id)
            when recorded == engine)
          id,
    };
    final pausedContainers = {
      for (final paused in _pausedWorkspaces.values) ...paused.keys,
    };
    final aliases = <String, Set<String>>{};
    final evidence = <String, _ResourceEvidence>{};
    final verifiedDigests = <String>{};
    for (final image in images) {
      final id = image.digest;
      if (id == null || !isFullImageId(id)) continue;
      evidence.putIfAbsent(id, _ResourceEvidence.new);
      aliases.putIfAbsent(id, () => {}).addAll([
        image.reference,
        ...image.repoDigests,
      ]);
      verifiedDigests.addAll([
        id,
        ...image.repoDigests
            .map((ref) => ref.split('@').last)
            .where(isFullImageId),
      ]);
    }
    final containers = await _resourceRead(_containers.readRuntimeContainers);
    var complete = containers != null;
    for (final container in containers ?? const <ContainerSnapshotInfo>[]) {
      final raw = container.rawConfiguration['docker'];
      final image = raw is Map ? raw['Image'] : null;
      final id = container.dockerId;
      if (id == null || image is! String || !isFullImageId(image)) {
        complete = false;
      } else {
        evidence[image]?.addUsers([id], owners);
      }
    }
    final directoryIdentities = <String, Future<String?>>{};
    Future<String?> readIdentity(String path) => directoryIdentities
        .putIfAbsent(path, () => registry.directoryIdentity(path));
    for (final record in records.where((row) => row.kind == 'image')) {
      final row = evidence[record.identity];
      if (row == null) continue;
      aliases[record.identity]!.add(record.reference);
      row.references.add('登记 · ${record.project} · ${record.reference}');
      final path = record.data['buildPath'];
      if (path is String) {
        if (await readIdentity(path) == record.data['buildDirectoryIdentity']) {
          row.paths.add(path);
          row.reasons.add('replacementUnverified');
        } else {
          row.reasons.add('directoryOwnershipUnverified');
        }
      }
      final dependents = records.where(
        (other) => other.links('dependsOn').contains(record.id),
      );
      if (dependents.isNotEmpty) row.reasons.add('projectReference');
      row.references.addAll(
        dependents.map((other) => '${other.project} · ${other.reference}'),
      );
    }
    final kube = await _resourceRead(
      () async => kubernetes?.readImageReferences(registry: registry),
    );
    for (final entry in evidence.entries) {
      final id = entry.key;
      final row = entry.value;
      final names = aliases[id]!;
      if (ProjectCleanup._keepsImage(records, id)) row.reasons.add('keep');
      if (pendingDeletes.contains(id)) row.reasons.add('deletePending');
      if (row.references.any(pausedContainers.contains)) {
        row.reasons.add('pausedThisRun');
      }
      if (!complete) row.reasons.add('inventoryIncomplete');
      final kubeEvidence = kube?.protectionFor(
        id,
        knownReferences: names,
        verifiedLocalDigests: verifiedDigests,
      );
      if (kubernetes != null) {
        row.reasons.addAll(
          kubeEvidence?.reasons ?? const ['kubernetesImageInventoryIncomplete'],
        );
      } else if (kubeEvidence != null) {
        row.reasons.addAll(kubeEvidence.reasons);
      }
      row.references.addAll(kubeEvidence?.references ?? const []);
      if (kubeEvidence?.reasons.contains('kubernetesPodImageId') ?? false) {
        row.inUse = true;
      }
      row.addStatic(
        await _resourceRead(
          () async => _readWorkspaceComposeImages?.call((
            path: row.paths.firstOrNull ?? '',
            previousImageId: id,
            currentImageId: id,
            previousReference: names.first,
            currentReference: names.first,
            previousAliases: names,
          )),
        ),
        'composeImage',
      );
      if (row.reasons.isEmpty && !row.inUse) row.eligible = true;
    }
    return evidence;
  }

  Future<Map<String, _ResourceEvidence>> _storageEvidence(
    DirectoryRegistry registry,
    String kind,
    Map<String, List<String>> registered,
    Map<String, String> owners,
    String engine,
  ) async {
    final run = _runWorkspaceDocker;
    if (run == null) return {};
    final result = <String, _ResourceEvidence>{};
    if (kind == 'network') {
      final inventory = await _workspaceNetworkInventory(run);
      final containers = await _containers.readRuntimeContainers();
      final reports = <Map<String, Object?>>[];
      final composeReads = <(String, String, String), Future<List<String>?>>{};
      Future<List<String>?> readCompose(
        String path,
        String project,
        String name,
      ) => composeReads.putIfAbsent(
        (path, project, name),
        () => _resourceRead(
          () async =>
              _readWorkspaceNetworkReferences?.call(path, project, name),
        ),
      );
      for (final entry in registered.entries) {
        if (!entry.value.any((id) => id.startsWith('compose-network:'))) {
          continue;
        }
        final candidates = <String, _Resource>{};
        await _appendWorkspaceNetworkCandidates(
          run: run,
          registry: registry,
          path: entry.key,
          containers: containers,
          candidates: candidates,
          retained: reports,
          observedInventory: inventory,
          isPausedDependency: (id, project) =>
              _pausedWorkspaceNetwork(entry.key, id, project),
          readReferences: readCompose,
        );
        final identity = await registry.directoryIdentity(entry.key);
        final scopeStatus = await registry.cleanupDirectoryStatus(
          entry.key,
          identity,
        );
        for (final candidate in candidates.values) {
          reports.add(
            scopeStatus == 'available'
                ? candidate.data
                : {
                    ...candidate.data,
                    'action': 'retain',
                    'reasons': ['ownerChanged'],
                  },
          );
        }
      }
      for (final entry in inventory.entries) {
        final id = entry.key;
        final native = entry.value;
        final name = native['Name'];
        if (name is! String) continue;
        final row = result[id] = _ResourceEvidence();
        final rawLabels = native['Labels'];
        final hasBuiltinRole =
            rawLabels is Map &&
            rawLabels['com.ghost233.resource.role'] is String &&
            (rawLabels['com.ghost233.resource.role'] as String).isNotEmpty;
        row.builtin =
            const {'bridge', 'host', 'none'}.contains(name) || hasBuiltinRole;
        if (row.builtin) row.reasons.add('builtin');
        try {
          row.addUsers(_networkContainerIds(native, containers), owners);
        } on FormatException {
          row.reasons.add('attachmentsUnverified');
          if (native['Containers'] case final Map members) {
            row.addUsers(members.keys.whereType<String>(), owners);
          }
        }
        final registeredPaths = registered.entries
            .where((entry) => entry.value.contains('compose-network:$id'))
            .map((entry) => entry.key);
        row.paths.addAll(registeredPaths);
        final project = (native['Labels'] as Map?)?[_networkProject];
        if (registeredPaths.any(
          (path) => _pausedWorkspaceNetwork(path, id, project),
        )) {
          row.reasons.add('pausedThisRun');
        }
        row.addStatic(
          await readCompose(
            registeredPaths.singleOrNull ?? '',
            project is String ? project : '',
            name,
          ),
          'composeNetwork',
        );
        for (final report in reports.where(
          (r) => r['kind'] == kind && r['identity'] == id,
        )) {
          row.addReport(report);
        }
        if (registeredPaths.isEmpty && !row.builtin) {
          row.reasons.add('ownershipUnverified');
        }
      }
    } else if (kind == 'volume') {
      final mounts = await _dockerVolumeReferences(run);
      final names = await readDockerVolumeNames(run);
      final volumes = <String, Map<String, dynamic>?>{
        for (final name in names)
          name: await _resourceRead(() => inspectDockerVolume(run, name)),
      };
      final observed = (engine: engine, rows: volumes, references: mounts);
      final reports = <Map<String, Object?>>[];
      for (final path in registered.keys) {
        final report = await _assessDockerDeepCleanup(
          registry,
          path,
          observed: observed,
        );
        final guard = report.candidates.isEmpty
            ? null
            : await _deepProtection(
                registry,
                path,
                await registry.directoryIdentity(path),
              );
        reports.addAll(report.retained);
        for (final candidate in report.candidates) {
          reports.add(
            guard == null
                ? candidate
                : {
                    ...candidate,
                    'action': 'retain',
                    'reasons': [guard],
                  },
          );
        }
      }
      for (final entry in volumes.entries) {
        final name = entry.key;
        final native = entry.value;
        if (native == null) {
          result[name] = _ResourceEvidence()..reasons.add('identityUnverified');
          continue;
        }
        final id = dockerVolumeIdentity(native, engine);
        if (id == null) {
          final row = result[name] = _ResourceEvidence()
            ..reasons.add('identityUnverified');
          row.addUsers(
            _volumeUsers(mounts, name, native['Mountpoint']),
            owners,
          );
          final rawLabels = native['Labels'];
          if (rawLabels is Map &&
              rawLabels['com.ghost233.resource.role'] is String &&
              (rawLabels['com.ghost233.resource.role'] as String).isNotEmpty) {
            row.builtin = true;
            row.reasons.add('builtin');
          }
          continue;
        }
        final row = result[id] = _ResourceEvidence();
        row.addUsers(_volumeUsers(mounts, name, native['Mountpoint']), owners);
        final paths = registered.entries
            .where((entry) => entry.value.contains('compose-volume:$id:$name'))
            .map((entry) => entry.key);
        row.paths.addAll(paths);
        final labels = native['Labels'] as Map;
        if (labels['com.ghost233.resource.role'] is String &&
            (labels['com.ghost233.resource.role'] as String).isNotEmpty) {
          row.builtin = true;
          row.reasons.add('builtin');
        }
        final project = labels[_workspaceComposeProject];
        final role = labels[composeVolumeRole];
        row.addStatic(
          await _resourceRead(
            () async => _readWorkspaceVolumeReferences?.call(
              paths.singleOrNull ?? '',
              project is String ? project : '',
              role is String ? role : '',
              name,
            ),
          ),
          'composeVolume',
        );
        for (final report in reports.where(
          (r) => r['kind'] == kind && r['reference'] == name,
        )) {
          if (report['identity'] == id) {
            row.addReport(report);
          } else if ((report['identity'], report['previousMounts']) case (
            null,
            final List historic,
          )) {
            row.references.addAll(historic.whereType<String>());
          }
        }
        if (!row.eligible) row.reasons.add('persistentData');
      }
    }
    return result;
  }
}

Future<T?> _resourceRead<T>(Future<T?> Function() read) async {
  try {
    return await read();
  } on Object {
    return null;
  }
}

class _ResourceEvidence {
  final paths = <String>{};
  final references = <String>{};
  final reasons = <String>{};
  bool builtin = false, inUse = false, eligible = false;

  void addUsers(Iterable<String> ids, Map<String, String> owners) {
    for (final id in ids) {
      references.add(id);
      if (owners[id] case final path?) paths.add(path);
      inUse = true;
    }
    if (inUse) reasons.add('containerReference');
  }

  void addStatic(List<String>? uses, String kind) {
    if (uses == null) {
      reasons.add('${kind}InventoryIncomplete');
    } else if (uses.isNotEmpty) {
      reasons.add('${kind}Reference');
      references.addAll(uses);
    }
  }

  void addReport(Map<String, Object?> report) {
    if (report['references'] case final List uses) {
      references.addAll(uses.whereType<String>());
    }
    if (report['previousMounts'] case final List uses) {
      references.addAll(uses.whereType<String>());
    }
    if (report['reasons'] case final List codes) {
      reasons.addAll(
        codes.whereType<String>().where((code) => code != 'eligible'),
      );
    }
    eligible |= const {
      'removeNetwork',
      'removeVolume',
    }.contains(report['action']);
  }

  ResourceProtection protection(Set<String> retainedPaths) {
    if (paths.any(retainedPaths.contains)) reasons.add('longTermRetention');
    final incomplete = reasons.any(
      (code) => ['Incomplete', 'Unverified', 'Changed'].any(code.endsWith),
    );
    final retained = reasons.any(
      (code) =>
          const {
            'keep',
            'pausedThisRun',
            'longTermRetention',
            'persistentData',
            'projectReference',
            'composeImageReference',
            'composeNetworkReference',
            'composeVolumeReference',
            'sharedNetwork',
            'dependentProtected',
            'deletePending',
            'operationPending',
          }.contains(code) ||
          code.startsWith('kubernetes') &&
              !code.endsWith('Incomplete') &&
              !code.endsWith('Unverified'),
    );
    return ResourceProtection(
      builtin: builtin,
      inUse: inUse,
      retained: retained,
      eligible: eligible,
      incomplete: incomplete,
      directoryKnown:
          !reasons.contains('directoryOwnershipUnverified') &&
          !reasons.contains('ownerChanged'),
      directories: paths,
      references: references,
      reasons: reasons,
    );
  }
}

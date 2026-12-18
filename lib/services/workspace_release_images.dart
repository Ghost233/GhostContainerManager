part of 'project_cleanup.dart';

extension _WorkspaceImages on ProjectCleanup {
  Future<void> _appendWorkspaceImages(
    String path,
    String directoryIdentity,
    List<_Resource> records,
    List<ContainerSnapshotInfo> containers,
    Map<String, _Resource> candidates,
    List<Map<String, Object?>> retained, {
    Future<KubernetesImageReferences> Function()? readKubernetesImages,
  }) async {
    final builds = records.where(
      (row) =>
          row.kind == 'image' &&
          row.data['buildPath'] == path &&
          row.data['buildDirectoryIdentity'] == directoryIdentity,
    );
    if (builds.isEmpty) return;
    final local = await _images.listImages();
    KubernetesImageReferences? kubernetes;
    try {
      kubernetes = await readKubernetesImages?.call();
    } on Object {
      // A failed read is represented as an incomplete reference inventory.
    }
    final verified = <String>{};
    for (final image in local) {
      if (image.digest case final String digest when isFullImageId(digest)) {
        verified.add(digest);
      }
      verified.addAll(
        image.repoDigests
            .map((reference) => reference.split('@').last)
            .where(isFullImageId),
      );
    }
    for (final row in builds) {
      final images = local.where((image) => image.digest == row.identity);
      if (images.isEmpty) continue;
      final tags = {
        for (final image in images)
          if (image.reference != row.identity) image.reference,
      };
      final aliases = {
        row.reference,
        ...tags,
        for (final image in images) ...image.repoDigests,
      };
      final references = <String>[];
      var complete = true;
      for (final container in containers) {
        final raw = container.rawConfiguration['docker'];
        final image = raw is Map ? raw['Image'] : null;
        if (image is! String || !isFullImageId(image)) complete = false;
        if (image == row.identity) references.add(container.dockerId!);
      }
      final external = kubernetes?.protectionFor(
        row.identity,
        knownReferences: aliases,
        verifiedLocalDigests: verified,
      );
      List<String>? compose;
      try {
        final callback = _readWorkspaceComposeImages;
        if (callback != null) {
          compose = await runZoned(
            () => callback((
              path: path,
              previousImageId: row.identity,
              previousReference: row.reference,
              currentImageId: row.identity,
              currentReference: row.reference,
              previousAliases: aliases,
            )),
            zoneValues: {#gcmExcludeComposeDirectory: path},
          );
        }
      } on Object {
        // Missing static definitions protect the image.
      }
      final reasons = [
        if (ProjectCleanup._keepsImage(records, row.identity)) 'keep',
        if (records.any(
          (other) =>
              other.id != row.id &&
              (other.identity == row.identity ||
                  other.links('dependsOn').contains(row.id)),
        ))
          'projectReference',
        if (tags.length > 1) 'sharedImageTags',
        if (!complete ||
            local.any((image) => !isFullImageId(image.digest ?? '')))
          'inventoryIncomplete',
        if (readKubernetesImages != null && kubernetes?.complete != true)
          'kubernetesImageInventoryIncomplete',
        ...?external?.reasons,
        if (compose == null)
          'composeImageInventoryIncomplete'
        else if (compose.isNotEmpty)
          'composeImageReference',
        if (references.any((id) => !candidates.containsKey(id)))
          'containerReference',
      ];
      final item = <String, Object?>{
        'id': row.identity,
        'identity': row.identity,
        'reference': row.reference,
        'kind': 'image',
        'path': path,
        'project': row.project,
        'recordId': row.id,
        'dependsOn': references,
        'references': [...references, ...?compose, ...?external?.references],
        'action': reasons.isEmpty ? 'deleteImage' : 'retain',
        'reason': reasons.firstOrNull ?? 'eligible',
        'reasons': reasons.isEmpty ? ['eligible'] : reasons.toSet().toList(),
        'dataEffect': '仅在无引用时移除该镜像，保留共享镜像层。',
      };
      if (reasons.isEmpty) {
        candidates[row.identity] = _Resource(item);
      } else {
        retained.add(item);
      }
    }
  }

  Future<bool> _workspaceDependencyPresent(RetainedCleanupRecord record) async {
    if (record.workspaceKind == 'image') {
      return _images.workspaceImagePresent(record.id);
    }
    final run = _runWorkspaceDocker;
    if (run == null) throw const FormatException('Docker CLI unavailable');
    return (await _workspaceNetworkInventory(run)).containsKey(record.id);
  }

  Future<RetainedCleanupOutcome> _executeWorkspaceDependency(
    _CleanupPlan plan,
    _Resource row,
    DirectoryRegistry registry,
    Future<void> Function() beforeDelete,
  ) async {
    RetainedCleanupOutcome skip(String reason) =>
        (status: RetainedCleanupStatus.skipped, reason: reason);
    if (!_clock().isBefore(plan.expiresAt)) return skip('planExpired');
    final path = plan.path!;
    final policy = await registry.cleanupPolicy(path);
    if (policy.longTermRetention ||
        policy.directoryIdentity != plan.directoryIdentity) {
      return skip('protectionChanged');
    }
    if (await _containers.readEngineId() != plan.workspaceEngineId) {
      return skip('engineChanged');
    }
    final containers = await _containers.readRuntimeContainers();
    if (containers.any((row) => !_isWorkspaceId(row.dockerId))) {
      return skip('inventoryIncomplete');
    }
    Future<void> authorize() async {
      if (!_clock().isBefore(plan.expiresAt) ||
          await _containers.readEngineId() != plan.workspaceEngineId) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '释放计划已过期或 Docker 端点已变化。',
        );
      }
      await beforeDelete();
    }

    if (row.kind == 'network') {
      final run = _runWorkspaceDocker;
      if (run == null) return skip('capabilityUnavailable');
      final project = row.data['composeProject'];
      if (_pausedWorkspaceNetwork(path, row.id, project)) {
        return skip('pausedThisRun');
      }
      final references = project is String
          ? await _readWorkspaceNetworkReferences?.call(
              path,
              project,
              row.reference,
            )
          : null;
      if (references == null) return skip('composeNetworkInventoryIncomplete');
      if (references.isNotEmpty) return skip('composeNetworkReference');
      final outcome = await _removeWorkspaceNetwork(
        run: run,
        row: row,
        containers: containers,
        beforeDelete: authorize,
      );
      return await _containers.readEngineId() == plan.workspaceEngineId
          ? outcome
          : (status: RetainedCleanupStatus.pending, reason: 'engineChanged');
    }
    if (!await _images.workspaceImagePresent(row.identity)) {
      if (await _containers.readEngineId() != plan.workspaceEngineId) {
        return skip('engineChanged');
      }
      return (
        status: RetainedCleanupStatus.alreadyAbsent,
        reason: 'absenceVerified',
      );
    }
    final current = <String, _Resource>{};
    await _appendWorkspaceImages(
      path,
      policy.directoryIdentity,
      await _all(),
      containers,
      current,
      [],
      readKubernetesImages: plan.workspaceKubernetes == null
          ? null
          : () => plan.workspaceKubernetes!.readImageReferences(
              registry: registry,
            ),
    );
    final fresh = current[row.id];
    if (fresh == null ||
        fresh.data['recordId'] != row.data['recordId'] ||
        fresh.links('dependsOn').isNotEmpty) {
      return skip('protectionChanged');
    }
    final outcome = await _images.deleteWorkspaceImage(
      row.identity,
      project: row.project,
      beforeDelete: authorize,
    );
    return await _containers.readEngineId() == plan.workspaceEngineId
        ? outcome
        : (status: RetainedCleanupStatus.pending, reason: 'engineChanged');
  }
}

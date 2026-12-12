part of 'project_cleanup.dart';

extension DeepCleanup on ProjectCleanup {
  Future<Map<String, Object?>> planDeepCleanup(
    DirectoryRegistry registry,
    String path,
    String? project, {
    KubernetesService? kubernetes,
  }) => _serial(() async {
    final identity = await registry.directoryIdentity(path);
    final protection = await _deepProtection(registry, path, identity);
    final engine = await _containers.readEngineId();
    final docker = await assessDockerDeepCleanup(registry, path);
    final kube = await kubernetes?.assessKubernetesDeepCleanup(path);
    final retained = [...docker.retained, ...?kube?.retained];
    final unavailable = [...docker.unavailable, ...?kube?.unavailable];
    final records = await registry.retainedCleanupRecords(path);
    final candidates = <String, _Resource>{};
    for (final row in [...docker.candidates, ...?kube?.candidates]) {
      final isDocker = row['engine'] == 'docker';
      final reason =
          protection ??
          (isDocker && (engine == null || row['engineId'] != engine)
              ? 'engineIdentityUnverified'
              : null);
      if (reason != null) {
        retained.add({
          ...row,
          'reason': reason,
          'reasons': [reason],
          'action': 'retain',
        });
      } else {
        final resource = _Resource(row);
        if (records.any(
          (record) =>
              record.id == resource.id && record.outcome.status.needsReadback,
        )) {
          retained.add({
            ...row,
            'reason': 'deletePending',
            'reasons': ['deletePending'],
            'action': 'retain',
          });
        } else {
          candidates[resource.id] = resource;
        }
      }
    }
    if (protection != null) {
      retained.add({
        'reference': path,
        'reason': protection,
        'action': 'retain',
      });
    }
    if (kubernetes == null) {
      unavailable.add({
        'engine': 'kubernetes',
        'reference': 'Kubernetes 持久卷',
        'reason': 'capabilityUnavailable',
        'action': 'retain',
      });
    }
    final now = _clock();
    final expiresAt = now.add(const Duration(minutes: 30));
    _plans.removeWhere((_, plan) => !now.isBefore(plan.expiresAt));
    final planId = candidates.isEmpty ? null : ProjectCleanup._token();
    if (planId != null) {
      _plans[planId] = _CleanupPlan(
        project,
        path,
        expiresAt,
        candidates,
        requestedPath: path,
        directoryIdentity: identity,
        deepCleanup: true,
        workspaceEngineId: engine,
        workspaceKubernetes: kubernetes,
      );
    }
    return {
      'path': path,
      'mode': CleanupPreviewMode.deep.name,
      'requiresApproval': true,
      'executable': planId != null,
      'planId': ?planId,
      if (planId != null) 'expiresAt': expiresAt.toUtc().toIso8601String(),
      'candidates': [
        for (final row in candidates.values)
          _workspaceCandidateForDisplay(row.data),
      ],
      'retained': retained,
      'unavailable': unavailable,
      'unassociated': [...docker.unassociated, ...?kube?.unassociated],
    };
  });

  Future<String?> _deepProtection(
    DirectoryRegistry registry,
    String path,
    String? identity,
  ) async {
    if (_pausedWorkspaces[path]?.isNotEmpty == true) return 'pausedThisRun';
    if (identity == null) return 'ownerChanged';
    final records = await registry.retainedCleanupRecords(path);
    if (!records.any(
      (record) =>
          record.directoryIdentity == identity &&
          (record.workspaceKind == 'container' ||
              record.kubernetesTarget?['kind'] == 'Deployment' ||
              record.kubernetesTarget?['kind'] == 'StatefulSet') &&
          (record.outcome.status == RetainedCleanupStatus.deleted ||
              record.outcome.status == RetainedCleanupStatus.alreadyAbsent),
    )) {
      return 'workspaceReleaseUnverified';
    }
    if (await registry.cleanupDirectoryStatus(path, identity) != 'available') {
      return 'ownerChanged';
    }
    if ((await registry.cleanupPolicy(path)).longTermRetention) {
      return 'longTermRetention';
    }
    if ((await registry.pendingIntents()).any(
      (intent) => intent.directory == path,
    )) {
      return 'operationPending';
    }
    return null;
  }

  Future<Map<String, Object?>> _executeDeepCleanup(
    _CleanupPlan plan,
    String planId,
    String id,
    DirectoryRegistry registry,
    RetainedCleanupSource source,
  ) async {
    final path = plan.path!;
    final row = plan.candidates[id]!;
    final docker = row.data['engine'] == 'docker';
    bool approvalCurrent() => _clock().isBefore(plan.expiresAt);
    var submitted = false;
    RetainedCleanupOutcome outcome;
    try {
      outcome = await registry.reclaimRetainedContainer(
        path,
        id,
        planId: planId,
        reference: row.reference,
        source: source,
        time: _clock(),
        expectedDirectoryIdentity: plan.directoryIdentity!,
        workspaceKind: 'volume',
        volumeTarget: row.data,
        reclaim: (_, _, beforeDelete) async {
          final protection = await _deepProtection(
            registry,
            path,
            plan.directoryIdentity,
          );
          if (protection != null) {
            return (status: RetainedCleanupStatus.skipped, reason: protection);
          }
          Future<void> journal() async {
            if (!approvalCurrent()) {
              throw const GcmException(GcmErrorCode.conflict, '深度清理计划已过期。');
            }
            await beforeDelete(
              engineId: docker ? plan.workspaceEngineId : null,
            );
            submitted = true;
          }

          if (docker) {
            return executeDockerDeepCleanup(
              registry,
              path,
              row.data,
              journal,
              approvalCurrent: approvalCurrent,
              executingPlan: planId,
            );
          }
          return plan.workspaceKubernetes!.executeKubernetesDeepCleanup(
            path,
            row.data,
            journal,
            approvalCurrent: approvalCurrent,
          );
        },
      );
    } on Object {
      outcome = (
        status: submitted
            ? RetainedCleanupStatus.pending
            : RetainedCleanupStatus.failed,
        reason: 'executionUnverified',
      );
    }
    final observation = await _observeDeepVolume(
      row.data,
      plan.workspaceKubernetes,
    );
    return {
      'path': path,
      'mode': CleanupPreviewMode.deep.name,
      'planId': planId,
      'deleted': [if (outcome.status == RetainedCleanupStatus.deleted) id],
      if (outcome.status == RetainedCleanupStatus.alreadyAbsent)
        'alreadyAbsent': [id],
      if (outcome.status.needsReadback) 'pending': [id],
      'skipped': [
        if (outcome.status == RetainedCleanupStatus.skipped)
          {'id': id, 'reason': outcome.reason},
      ],
      'failed': [
        if (outcome.status == RetainedCleanupStatus.failed)
          {'id': id, 'error': outcome.reason},
      ],
      'volumes': [
        {
          'id': id,
          'reference': row.reference,
          'kind': row.kind,
          'engine': row.data['engine'],
          'status': outcome.status.name,
          'reason': outcome.reason,
          'observation': observation,
        },
      ],
    };
  }

  Future<Map<String, Object?>> _observeDeepVolume(
    Map<String, Object?> target,
    KubernetesService? kubernetes,
  ) async {
    try {
      if (target['engine'] == 'docker') {
        return await observeDockerDeepCleanup(target);
      }
      if (kubernetes != null) {
        return await kubernetes.observeKubernetesDeepCleanup(target);
      }
    } on Object {
      // Durable submission stays pending when its target cannot be read.
    }
    return {
      'observation': 'unavailable',
      'progress': 'unavailable',
      'data': 'unknown',
      if (target['engine'] == 'docker') 'volume': 'unavailable',
      if (target['engine'] == 'kubernetes') ...{
        'pvc': 'unavailable',
        'pv': 'unavailable',
      },
    };
  }
}

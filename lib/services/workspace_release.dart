part of 'project_cleanup.dart';

const _workspaceComposeProject = 'com.docker.compose.project';
const _workspaceComposeService = 'com.docker.compose.service';
const _workspaceWorkingDirectory = 'com.docker.compose.project.working_dir';
const _workspaceConfigFiles = 'com.docker.compose.project.config_files';
const _workspaceDrainUrl = 'io.ghost233.gcm.rollout.url';

typedef _WorkspaceAssessment = ({
  Map<String, _Resource> candidates,
  List<Map<String, Object?>> retained,
  List<Map<String, Object?>> unavailable,
});

extension WorkspaceRelease on ProjectCleanup {
  Future<void> appendWorkspaceReleasePreview(
    DirectoryRegistry registry,
    String path,
    List<Map<String, Object?>> retained,
    List<Map<String, Object?>> confirmationRequired,
    List<Map<String, Object?>> unavailable, {
    Future<KubernetesImageReferences> Function()? readKubernetesImages,
  }) => _serial(() async {
    final assessment = await _assessWorkspace(
      registry,
      path,
      readKubernetesImages: readKubernetesImages,
    );
    final reviewed = {
      ...assessment.candidates.keys,
      for (final row in assessment.retained) row['id'],
    };
    retained.removeWhere((row) => reviewed.contains(row['id']));
    retained.addAll(assessment.retained);
    confirmationRequired.addAll(
      assessment.candidates.values.map((row) => row.data),
    );
    unavailable.addAll(assessment.unavailable);
  });

  Future<Map<String, Object?>> planWorkspaceRelease(
    DirectoryRegistry registry,
    String path,
    String? project, {
    KubernetesService? kubernetes,
    WorkspacePowerAction? workspaceAction,
    bool preauthorized = false,
  }) => _serial(() async {
    final authorization = preauthorized
        ? await registry.cleanupPolicy(path)
        : null;
    final identity = await registry.directoryIdentity(path);
    final engine = await _containers.readEngineId();
    final assessment = workspaceAction == WorkspacePowerAction.resume
        ? await _assessWorkspaceResume(
            registry,
            path,
            identity,
            engine,
            kubernetes,
          )
        : await _assessWorkspace(
            registry,
            path,
            readKubernetesImages: kubernetes == null
                ? null
                : () => kubernetes.readImageReferences(registry: registry),
            containersOnly: workspaceAction != null,
            workspaceAction: workspaceAction,
            preauthorized: preauthorized,
          );
    final kube = workspaceAction == WorkspacePowerAction.resume
        ? null
        : await kubernetes?.assessKubernetesWorkspaceRelease(
            path,
            workspaceAction: workspaceAction,
            preauthorized: preauthorized,
          );
    if (kube != null) {
      assessment.retained.addAll(kube.retained);
      assessment.unavailable.addAll(kube.unavailable);
    }
    final dockerReady =
        engine != null && await _containers.readEngineId() == engine;
    if (!dockerReady) {
      assessment.candidates.removeWhere(
        (_, item) => item.data['engine'] != 'kubernetes',
      );
    }
    if (kube != null) {
      for (final row in kube.candidates) {
        final resource = _Resource(row);
        assessment.candidates[resource.id] = resource;
      }
    }
    final policyCurrent = authorization?.sameWorkspaceAuthorization(
      await registry.cleanupPolicy(path),
    );
    if (preauthorized) {
      // Dependencies need the completed use of a registered consumer. An
      // orphan has no such evidence and stays out of automatic release.
      final rejected = <String, String>{};
      for (final row in assessment.candidates.values) {
        if (policyCurrent != true) {
          rejected[row.id] = 'workspacePreauthorizationRequired';
        } else if (const {'image', 'network'}.contains(row.kind) &&
            row.links('dependsOn').isEmpty) {
          rejected[row.id] = 'taskEndUnverified';
        }
      }
      bool changed;
      do {
        changed = false;
        for (final row in assessment.candidates.values) {
          if (!rejected.containsKey(row.id) &&
              row
                  .links('dependsOn')
                  .any(
                    (id) =>
                        rejected.containsKey(id) ||
                        !assessment.candidates.containsKey(id),
                  )) {
            rejected[row.id] = 'dependentResourceRetained';
            changed = true;
          }
        }
      } while (changed);
      for (final entry in rejected.entries) {
        final row = assessment.candidates.remove(entry.key)!;
        assessment.retained.add(_retainedWorkspaceRow(row.data, entry.value));
      }
    }
    final expiresAt = _clock().add(const Duration(minutes: 30));
    _plans.removeWhere((_, plan) => !_clock().isBefore(plan.expiresAt));
    final canApprove =
        identity != null &&
        (assessment.candidates.isNotEmpty ||
            (!preauthorized && workspaceAction == null && dockerReady)) &&
        await registry.directoryIdentity(path) == identity;
    final planId = canApprove ? ProjectCleanup._token() : null;
    if (planId != null) {
      _plans[planId] = _CleanupPlan(
        project,
        path,
        expiresAt,
        assessment.candidates,
        requestedPath: path,
        directoryIdentity: identity,
        workspaceRelease: true,
        workspaceAuthorization: authorization,
        workspaceAction: workspaceAction,
        workspaceEngineId: dockerReady ? engine : null,
        workspaceKubernetes: kubernetes,
      );
    }
    return {
      'path': path,
      'mode': CleanupPreviewMode.workspace.name,
      'workspaceAction': ?workspaceAction?.name,
      'requiresApproval': !preauthorized || !canApprove,
      if (preauthorized) ...{
        'preauthorized': true,
        'workspaceReleasePreauthorized': policyCurrent,
        'unassociated': kube?.unassociated ?? const [],
      },
      'executable': canApprove,
      'planId': ?planId,
      if (planId != null) 'expiresAt': expiresAt.toUtc().toIso8601String(),
      'candidates': [
        if (canApprove)
          for (final row in assessment.candidates.values)
            _workspaceCandidateForDisplay(row.data),
      ],
      'retained': assessment.retained
          .map(_workspaceCandidateForDisplay)
          .toList(),
      'unavailable': assessment.unavailable,
    };
  });

  Future<T> withWorkspaceReleaseLocks<T>(
    DirectoryRegistry registry,
    String planId,
    List<String> approved,
    Future<T> Function() action,
  ) {
    final plan = _plans[planId];
    final projects = {
      if (plan?.workspaceEngineId != null)
        for (final id in approved)
          if (plan!.candidates[id]?.data['composeProject']
              case final String project)
            project,
    }.toList()..sort();
    final namespaces =
        {
          if (plan?.workspaceRelease == true || plan?.deepCleanup == true)
            for (final id in approved)
              if (plan!.candidates[id]?.data case {
                'engine': 'kubernetes',
                'targetId': final String target,
                'namespace': final String namespace,
              })
                (target, namespace),
        }.toList()..sort((a, b) {
          final target = a.$1.compareTo(b.$1);
          return target == 0 ? a.$2.compareTo(b.$2) : target;
        });
    // Both launch paths can record image history while holding their locks.
    // Acquire runtime locks before entering the cleanup queue.
    Future<T> acquireNamespaces(int index) {
      if (index == namespaces.length) return action();
      final (target, namespace) = namespaces[index];
      return registry.withKubernetesNamespaceLock(
        target,
        namespace,
        () => acquireNamespaces(index + 1),
        onlyIfIdle: true,
      );
    }

    Future<T> acquire(int index) => index == projects.length
        ? acquireNamespaces(0)
        : registry.withComposeProjectLock(
            projects[index],
            () => acquire(index + 1),
            onlyIfIdle: true,
          );
    return acquire(0);
  }

  Future<_WorkspaceAssessment> _assessWorkspace(
    DirectoryRegistry registry,
    String path, {
    String? executingPlan,
    Future<KubernetesImageReferences> Function()? readKubernetesImages,
    bool containersOnly = false,
    WorkspacePowerAction? workspaceAction,
    bool preauthorized = false,
    String? executingContainer,
    String? stoppedByThisRelease,
  }) async {
    final candidates = <String, _Resource>{};
    final retained = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[];
    final result = (
      candidates: candidates,
      retained: retained,
      unavailable: unavailable,
    );
    try {
      final ids = await registry.currentContainerIds(path);
      final sources = await registry.composeSources(path);
      final created = await registry.workspaceCreationIntents(path);
      final oneOff = await registry.retainedContainerRegistrations(path);
      final policy = await registry.cleanupPolicy(path);
      final current = await _containers.readRuntimeContainers();
      if (current.any((row) => !_isWorkspaceId(row.dockerId)) ||
          current.map((row) => row.dockerId).toSet().length != current.length) {
        throw const FormatException('Incomplete container inventory');
      }
      final pending = (await registry.pendingIntents()).any(
        (intent) => intent.directory == path,
      );
      final auditPending = {
        for (final record in await registry.retainedCleanupRecords(path))
          if (record.planId != executingPlan &&
              record.outcome.status.needsReadback)
            record.id,
      };
      final legacy = await _all();
      final ownership = await registry.cleanupDirectoryStatus(
        path,
        policy.directoryIdentity,
      );
      final busyCompose = <String, bool>{};
      for (final live in current.where((row) => ids.contains(row.dockerId))) {
        final id = live.dockerId!;
        final compose = live.labels[_workspaceComposeProject];
        if (executingPlan == null &&
            compose != null &&
            !busyCompose.containsKey(compose)) {
          busyCompose[compose] = await registry.composeProjectBusy(compose);
        }
        final service = live.labels[_workspaceComposeService];
        final source = sources[id];
        final creation = created[id];
        final raw = live.rawConfiguration['docker'];
        final host = raw is Map ? raw['HostConfig'] : null;
        final state = raw is Map ? raw['State'] : null;
        final running =
            live.state == ContainerState.running &&
            state is Map &&
            state['Running'] == true &&
            state['Status'] == 'running';
        final stopped = ProjectCleanup._stoppedExit(live) != null;
        final power = workspaceAction != null;
        final resume = workspaceAction == WorkspacePowerAction.resume;
        final workload = compose == null
            ? creation != null &&
                  creation.runtimeName == live.id &&
                  live.labels[ContainerRuntimeIdentityService.operationLabel] ==
                      creation.operationId
            : source != null &&
                  source.projectName == compose &&
                  service != null &&
                  service.isNotEmpty &&
                  await _matchesReleaseSource(live, source, path);
        final siblings = current.where(
          (other) =>
              compose != null &&
              other.labels[_workspaceComposeProject] == compose,
        );
        final dependents = [
          for (final other in current)
            if (other.dockerId != id && _workspaceDependsOn(other, live))
              other.dockerId!,
        ];
        final hasDrainUrl = live.labels.containsKey(_workspaceDrainUrl);
        final reason = <String>[
          if (!workload) 'exclusiveUseUnknown',
          if (!resume && running && _workspaceHasExec(raw))
            'exclusiveUseUnknown',
          if (!power && policy.longTermRetention) 'longTermRetention',
          if (!power && _pausedWorkspaces[path]?.containsKey(id) == true)
            'pausedThisRun',
          if (pending ||
              auditPending.contains(id) ||
              busyCompose[compose] == true ||
              ((executingPlan == null ||
                      (preauthorized && id != executingContainer)) &&
                  _containers.hasContainerOperation(live.id, id)))
            'operationPending',
          if (ownership != 'available') 'ownerChanged',
          if (siblings.any(
            (other) =>
                !ids.contains(other.dockerId) ||
                !sources.containsKey(other.dockerId),
          ))
            'sharedComposeProject',
          if (live.labels['com.docker.compose.oneoff']?.toLowerCase() ==
                  'true' ||
              oneOff.any((row) => row.id == id))
            'retainedTask',
          if (oneOff.any((row) => row.dependsOn.contains(id)) ||
              legacy.any(
                (row) =>
                    row.kind == 'container' &&
                    (row.reference == id || row.reference == live.id),
              ))
            'projectReference',
          if (host is! Map ||
              host['AutoRemove'] != false ||
              live.labels.containsKey('io.kubernetes.pod.uid'))
            'lifecycleUnverified',
          if (!running && !stopped) 'exitUnverified',
          if (power && !(resume ? stopped : running))
            resume ? 'stateChanged' : 'originallyStopped',
          if (power && dependents.isNotEmpty) 'dependentContainer',
          if (power &&
              (state is! Map ||
                  state['StartedAt'] is! String ||
                  DateTime.tryParse(state['StartedAt'] as String) == null))
            'identityUnverified',
          if (!resume &&
              running &&
              (_workspaceHasExec(raw) ||
                  (!preauthorized &&
                      hasDrainUrl &&
                      !await _readWorkspaceDrain(live))))
            'exclusiveUseUnknown',
        ];
        String? sourceDigest;
        if ((power || preauthorized) && reason.isEmpty && source != null) {
          sourceDigest = await _composeSourceDigest(source);
        }
        if (preauthorized &&
            reason.isEmpty &&
            (sourceDigest == null ||
                (id != stoppedByThisRelease &&
                    (running || hasDrainUrl) &&
                    !await _readWorkspaceDrain(live, requireTaskEnd: true)))) {
          reason.add('taskEndUnverified');
        }
        final row = <String, Object?>{
          'id': id,
          'identity': id,
          'kind': 'container',
          'reference': live.id,
          'path': path,
          'composeProject': ?compose,
          'service': ?service,
          'state': live.state.wireName,
          'startedAt': state is Map ? state['StartedAt'] : null,
          'finishedAt': ProjectCleanup._stoppedExit(live),
          'dependsOn': dependents,
          'references': [if (live.image.isNotEmpty) live.image, ...dependents],
          if (power) 'originalReplicas': 1,
          if (power) 'networks': _workspaceNetworkIds(raw),
          if (power || preauthorized) 'sourceDigest': ?sourceDigest,
          if (preauthorized) 'drainUrl': ?live.labels[_workspaceDrainUrl],
          if (power) 'restartCount': raw is Map ? raw['RestartCount'] : null,
          if (power) 'drainUrl': ?live.labels[_workspaceDrainUrl],
          if (!resume && running && !hasDrainUrl)
            'drainMode': 'standardGracefulStop',
          'dataEffect': power
              ? (hasDrainUrl
                    ? '保留容器、镜像、数据卷和宿主挂载。'
                    : '未声明排空探针，将通过标准 docker stop 优雅停止并保留容器、镜像、数据卷和宿主挂载。')
              : (running && !hasDrainUrl
                    ? '未声明排空探针，将在审批后通过标准 docker stop 停止并移除容器可写层，保留数据卷和宿主挂载。'
                    : '移除容器可写层，保留数据卷和宿主挂载。'),
          'action': reason.isNotEmpty
              ? 'retain'
              : power
              ? (resume ? 'startContainer' : 'stopContainer')
              : running
              ? 'stopAndRemoveContainer'
              : 'removeStoppedContainer',
          'reason': reason.firstOrNull ?? 'eligible',
          'reasons': reason.isEmpty ? ['eligible'] : reason,
        };
        if (reason.isEmpty) {
          candidates[id] = _Resource(row);
        } else {
          retained.add(row);
        }
      }
      if (preauthorized) {
        final protectedCompose = {
          for (final row in retained)
            if (row['composeProject'] case final String project) project,
        };
        candidates.removeWhere((_, row) {
          if (!protectedCompose.contains(row.data['composeProject'])) {
            return false;
          }
          retained.add(_retainedWorkspaceRow(row.data, 'sharedComposeProject'));
          return true;
        });
      }
      if (!containersOnly &&
          !pending &&
          !policy.longTermRetention &&
          ownership == 'available') {
        if (_runWorkspaceDocker case final run?) {
          try {
            await _appendWorkspaceNetworkCandidates(
              run: run,
              registry: registry,
              path: path,
              containers: current,
              candidates: candidates,
              retained: retained,
              isPausedDependency: (id, project) =>
                  _pausedWorkspaceNetwork(path, id, project),
              readReferences: _readWorkspaceNetworkReferences,
            );
          } on Object {
            unavailable.add({
              'reference': 'Docker 网络',
              'reason': 'inventoryIncomplete',
              'action': 'retain',
            });
          }
        }
        await _appendWorkspaceImages(
          path,
          policy.directoryIdentity,
          legacy,
          current,
          candidates,
          retained,
          readKubernetesImages: readKubernetesImages,
        );
      }
    } on Object {
      candidates.clear();
      unavailable.add({
        'reference': 'Docker 工作区',
        'reason': 'inventoryIncomplete',
        'action': 'retain',
      });
    }
    return result;
  }

  Future<Map<String, Object?>> _executeWorkspaceRelease(
    _CleanupPlan plan,
    String planId,
    List<String> approved,
    DirectoryRegistry registry,
    RetainedCleanupSource source,
  ) async {
    final path = plan.path!;
    final preauthorized = plan.workspaceAuthorization != null;
    final deleted = <String>[];
    final alreadyAbsent = <String>[];
    final pending = <String>[];
    final skipped = <Map<String, Object?>>[];
    final failed = <Map<String, Object?>>[];
    final remaining = approved.toSet();
    final exitCodes = <String, int>{};
    while (remaining.isNotEmpty) {
      final phase = remaining
          .map((id) => _phase(plan.candidates[id]!))
          .reduce(min);
      final inPhase = remaining.where(
        (id) => _phase(plan.candidates[id]!) == phase,
      );
      final id = inPhase.firstWhere(
        (id) =>
            !plan.candidates[id]!.links('dependsOn').any(remaining.contains),
        orElse: () => inPhase.first,
      );
      remaining.remove(id);
      final row = plan.candidates[id]!;
      final running = row.data['action'] == 'stopAndRemoveContainer';
      final kubernetesTarget = row.data['engine'] == 'kubernetes'
          ? {
              for (final key in const [
                'targetId',
                'namespace',
                'namespaceUid',
                'kind',
                'reference',
                'identity',
                'children',
              ])
                key: row.data[key],
            }
          : null;
      int? observedExitCode;
      try {
        Future<RetainedCleanupOutcome>
        execute() => registry.reclaimRetainedContainer(
          path,
          id,
          planId: planId,
          reference: row.reference,
          source: preauthorized ? RetainedCleanupSource.preauthorized : source,
          workspaceAuthorization: plan.workspaceAuthorization,
          time: _clock(),
          expectedDirectoryIdentity: plan.directoryIdentity!,
          workspaceKind: kubernetesTarget == null ? row.kind : 'kubernetes',
          kubernetesTarget: kubernetesTarget,
          reclaim: (_, _, beforeDelete) async {
            if (row
                .links('dependsOn')
                .any(
                  (id) => !deleted.contains(id) && !alreadyAbsent.contains(id),
                )) {
              return (
                status: RetainedCleanupStatus.skipped,
                reason: kubernetesTarget == null
                    ? 'dependentContainer'
                    : 'dependentKubernetesObject',
              );
            }
            if (kubernetesTarget != null) {
              if (!_clock().isBefore(plan.expiresAt)) {
                return (
                  status: RetainedCleanupStatus.skipped,
                  reason: 'planExpired',
                );
              }
              bool approvalCurrent() => _clock().isBefore(plan.expiresAt);
              return plan.workspaceKubernetes!
                  .executeKubernetesWorkspaceRelease(
                    path,
                    row.data,
                    () async {
                      if (!approvalCurrent()) {
                        throw const GcmException(
                          GcmErrorCode.conflict,
                          '释放计划已过期。',
                        );
                      }
                      await beforeDelete(
                        workspaceVolumes:
                            (row.data['workspaceVolumes'] as List?)
                                ?.cast<Map<String, Object?>>(),
                      );
                    },
                    approvalCurrent: approvalCurrent,
                    preauthorized: preauthorized,
                  );
            }
            if (row.kind != 'container') {
              return _executeWorkspaceDependency(
                plan,
                row,
                registry,
                () => beforeDelete(engineId: plan.workspaceEngineId),
              );
            }
            var drained = false;
            Future<String?> validate({required bool stopping}) async {
              if (!_clock().isBefore(plan.expiresAt)) return 'planExpired';
              if (await registry.directoryIdentity(path) !=
                  plan.directoryIdentity) {
                return 'ownerChanged';
              }
              if (await _containers.readEngineId() != plan.workspaceEngineId) {
                return 'engineChanged';
              }
              final current = await _containers.inspectForCleanup(
                id,
                readInventory: _containers.readRuntimeContainers,
              );
              if (current == null) {
                final replacement = await _containers.inspectForCleanup(
                  row.reference,
                  readInventory: _containers.readRuntimeContainers,
                );
                if (await _containers.readEngineId() !=
                    plan.workspaceEngineId) {
                  return 'engineChanged';
                }
                return replacement == null ? 'missing' : 'identityChanged';
              }
              if (current.dockerId != id || current.id != row.reference) {
                return 'identityChanged';
              }
              final raw = current.rawConfiguration['docker'];
              final state = raw is Map ? raw['State'] : null;
              final assessment = await _assessWorkspace(
                registry,
                path,
                executingPlan: planId,
                containersOnly: true,
                preauthorized: preauthorized,
                executingContainer: id,
                stoppedByThisRelease: running && !stopping ? id : null,
              );
              final match = assessment.candidates[id];
              if (match == null) {
                if (!preauthorized) return 'protectionChanged';
                return assessment.retained
                            .where((item) => item['id'] == id)
                            .firstOrNull?['reason']
                        as String? ??
                    'protectionChanged';
              }
              if (preauthorized &&
                  (match.data['sourceDigest'] != row.data['sourceDigest'] ||
                      match.data['drainUrl'] != row.data['drainUrl'])) {
                return 'sourceChanged';
              }
              if (state is! Map ||
                  state['StartedAt'] != row.data['startedAt'] ||
                  match.data['composeProject'] != row.data['composeProject'] ||
                  match.data['service'] != row.data['service']) {
                return 'identityChanged';
              }
              if (match.links('dependsOn').isNotEmpty) {
                return 'dependentContainer';
              }
              if (stopping) {
                if (match.data['action'] != 'stopAndRemoveContainer') {
                  return 'stateChanged';
                }
                if (drained &&
                    !await _readWorkspaceDrain(current, requireDrained: true)) {
                  return 'drainUnverified';
                }
                return await _containers.readEngineId() ==
                        plan.workspaceEngineId
                    ? null
                    : 'engineChanged';
              }
              final exit = ProjectCleanup._stoppedExit(current);
              if (exit == null) {
                return running ? 'exitUnverified' : 'stateChanged';
              }
              if (state['ExitCode'] case final int code) {
                observedExitCode = code;
              }
              if (await _containers.readEngineId() != plan.workspaceEngineId) {
                return 'engineChanged';
              }
              return running || exit == row.data['finishedAt']
                  ? null
                  : 'stateChanged';
            }

            final current = await _containers.inspectForCleanup(id);
            final raw = current?.rawConfiguration['docker'];
            final config = raw is Map ? raw['Config'] : null;
            final timeout = config is Map ? config['StopTimeout'] : null;
            final hasDrainUrl =
                current?.labels.containsKey(_workspaceDrainUrl) ?? false;
            var submitted = false;
            final volumes = current == null
                ? null
                : await inspectWorkspaceReleaseVolumes(
                    registry,
                    path,
                    current,
                    expectedEngineId: plan.workspaceEngineId,
                  );
            final reason = await _containers.deleteStoppedDockerContainer(
              id,
              name: row.reference,
              recheck: () => validate(stopping: false),
              beforeStop: running ? () => validate(stopping: true) : null,
              drain: running && current != null && hasDrainUrl
                  ? () async => drained = await _readWorkspaceDrain(
                      current,
                      initiate: !preauthorized,
                      requireTaskEnd: preauthorized,
                      beforePost: () => _clock().isBefore(plan.expiresAt),
                    )
                  : null,
              verifyEngine: () async =>
                  await _containers.readEngineId() == plan.workspaceEngineId,
              stopTimeoutSeconds: timeout is int && timeout >= 0 ? timeout : 10,
              beforeDelete: () async {
                await beforeDelete(
                  engineId: plan.workspaceEngineId,
                  workspaceVolumes: volumes,
                );
                submitted = true;
              },
            );
            return switch (reason) {
              null => (
                status: RetainedCleanupStatus.deleted,
                reason: 'absenceVerified',
              ),
              'missing' => (
                status: RetainedCleanupStatus.alreadyAbsent,
                reason: reason,
              ),
              'stillPresent' ||
              'submissionUnverified' ||
              'readbackUnavailable' => (
                status: RetainedCleanupStatus.pending,
                reason: reason,
              ),
              'permissionDenied' => (
                status: RetainedCleanupStatus.failed,
                reason: reason,
              ),
              _ when submitted => (
                status: RetainedCleanupStatus.pending,
                reason: reason,
              ),
              _ => (status: RetainedCleanupStatus.skipped, reason: reason),
            };
          },
        );
        final outcome = await (row.kind == 'image'
            ? _images.serializeImageRetention(execute)
            : execute());
        switch (outcome.status) {
          case RetainedCleanupStatus.deleted:
            deleted.add(id);
            if (observedExitCode != null) {
              exitCodes[id] = observedExitCode!;
            }
          case RetainedCleanupStatus.alreadyAbsent:
            alreadyAbsent.add(id);
          case RetainedCleanupStatus.submitted || RetainedCleanupStatus.pending:
            pending.add(id);
          case RetainedCleanupStatus.skipped:
            skipped.add({'id': id, 'reason': outcome.reason});
          case RetainedCleanupStatus.failed:
            failed.add({'id': id, 'error': outcome.reason});
        }
      } on Object {
        failed.add({'id': id, 'error': 'executionUnverified'});
      }
    }
    return {
      'path': path,
      'mode': 'workspace',
      'planId': planId,
      if (preauthorized) 'preauthorized': true,
      'deleted': deleted,
      if (exitCodes.isNotEmpty) 'exitCodes': exitCodes,
      if (alreadyAbsent.isNotEmpty) 'alreadyAbsent': alreadyAbsent,
      if (pending.isNotEmpty) 'pending': pending,
      'skipped': skipped,
      'failed': failed,
    };
  }

  int _phase(_Resource row) => switch (row.kind) {
    'HorizontalPodAutoscaler' || 'Ingress' => 0,
    'container' ||
    'Deployment' ||
    'StatefulSet' ||
    'DaemonSet' ||
    'CronJob' => 1,
    'network' || 'Service' || 'NetworkPolicy' => 2,
    'ConfigMap' || 'Secret' => 3,
    _ => 4,
  };
}

Map<String, Object?> _retainedWorkspaceRow(
  Map<String, Object?> row,
  String reason,
) => {
  ...row,
  'action': 'retain',
  'reason': reason,
  'reasons': [reason],
};

Map<String, Object?> _workspaceCandidateForDisplay(Map<String, Object?> row) =>
    {...row}..removeWhere(
      (key, _) => const {
        'drainUrl',
        'sourceDigest',
        'specDigest',
        'workspaceVolumes',
      }.contains(key),
    );

bool _isWorkspaceId(String? value) =>
    value != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

Future<bool> _matchesReleaseSource(
  ContainerSnapshotInfo live,
  ComposeProjectInput source,
  String path,
) async {
  final working = File(source.files.first).parent.path;
  if (live.labels[_workspaceWorkingDirectory] != working ||
      live.labels[_workspaceConfigFiles] != source.files.join(',')) {
    return false;
  }
  for (final file in [...source.files, ...source.envFiles]) {
    if (!file.startsWith(path == '/' ? '/' : '$path/') ||
        !await File(file).exists() ||
        await File(file).resolveSymbolicLinks() != file) {
      return false;
    }
  }
  return true;
}

bool _workspaceDependsOn(
  ContainerSnapshotInfo dependent,
  ContainerSnapshotInfo target,
) {
  final raw = dependent.rawConfiguration['docker'];
  final host = raw is Map ? raw['HostConfig'] : null;
  if (host is Map) {
    final keys = {target.id, target.dockerId};
    for (final field in ['NetworkMode', 'IpcMode', 'PidMode']) {
      final value = host[field];
      if (value is String &&
          value.startsWith('container:') &&
          keys.contains(value.substring(10))) {
        return true;
      }
    }
    for (final field in ['Links', 'VolumesFrom']) {
      final values = host[field];
      if (values is List &&
          values.whereType<String>().any(
            (value) => keys.contains(
              value.split(':').first.replaceFirst(RegExp(r'^/'), ''),
            ),
          )) {
        return true;
      }
    }
  }
  final project = target.labels[_workspaceComposeProject];
  final service = target.labels[_workspaceComposeService];
  final value = dependent.labels['com.docker.compose.depends_on'];
  return project != null &&
      dependent.labels[_workspaceComposeProject] == project &&
      service != null &&
      value != null &&
      value.split(',').any((entry) => entry.split(':').first == service);
}

bool _workspaceHasExec(Object? raw) =>
    raw is! Map ||
    !raw.containsKey('ExecIDs') ||
    (raw['ExecIDs'] != null &&
        (raw['ExecIDs'] is! List || (raw['ExecIDs'] as List).isNotEmpty));

Future<bool> _readWorkspaceDrain(
  ContainerSnapshotInfo target, {
  bool initiate = false,
  bool requireDrained = false,
  bool requireTaskEnd = false,
  bool Function()? beforePost,
}) async {
  final uri = workspaceDrainUri(target.labels[_workspaceDrainUrl]);
  final id = target.dockerId;
  return uri != null &&
      id != null &&
      await readWorkspaceDrain(
        uri,
        {'containerId': id},
        initiate: initiate,
        requireDrained: requireDrained,
        requireTaskEnd: requireTaskEnd,
        beforePost: beforePost,
      );
}

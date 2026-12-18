part of 'project_cleanup.dart';

typedef _PausedWorkspaceResource = ({
  String directoryIdentity,
  String? engineId,
  _Resource resource,
});

extension on ProjectCleanup {
  bool _pausedWorkspaceNetwork(String path, String id, Object? project) =>
      _pausedWorkspaces.entries.any(
        (directory) => directory.value.values.any(
          (snapshot) =>
              snapshot.engineId != null &&
              (snapshot.resource.links('networks').contains(id) ||
                  (directory.key == path &&
                      project != null &&
                      project == snapshot.resource.data['composeProject'])),
        ),
      );

  Future<_WorkspaceAssessment> _assessWorkspaceResume(
    DirectoryRegistry registry,
    String path,
    String? identity,
    String? engine,
    KubernetesService? kubernetes,
  ) async {
    final candidates = <String, _Resource>{};
    final retained = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[];
    final paused = _pausedWorkspaces[path]?.values ?? const [];
    final docker =
        paused.any(
          (entry) => entry.engineId != null && entry.engineId == engine,
        )
        ? await _assessWorkspace(
            registry,
            path,
            containersOnly: true,
            workspaceAction: WorkspacePowerAction.resume,
          )
        : null;
    final kube = paused.any((entry) => entry.engineId == null)
        ? await kubernetes?.assessKubernetesWorkspaceRelease(
            path,
            workspaceAction: WorkspacePowerAction.resume,
          )
        : null;
    unavailable.addAll([...?docker?.unavailable, ...?kube?.unavailable]);
    for (final entry in paused) {
      final row = entry.resource;
      final live = row.data['engine'] == 'kubernetes'
          ? kube?.candidates.where((item) => item['id'] == row.id).singleOrNull
          : docker?.candidates[row.id]?.data;
      final reason = switch (entry) {
        _ when entry.directoryIdentity != identity => 'ownerChanged',
        _ when entry.engineId != null && entry.engineId != engine =>
          'engineChanged',
        _ when live == null => 'identityOrProtectionChanged',
        _ when !_samePowerState(row.data, live) => 'stateChanged',
        _ => null,
      };
      if (reason == null) {
        candidates[row.id] = row;
      } else {
        retained.add({
          ...row.data,
          'action': 'retain',
          'reason': reason,
          'reasons': [reason],
        });
      }
    }
    return (
      candidates: candidates,
      retained: retained,
      unavailable: unavailable,
    );
  }

  Future<Map<String, Object?>> _executeWorkspacePower(
    _CleanupPlan plan,
    String planId,
    List<String> approved,
    DirectoryRegistry registry,
  ) async {
    final path = plan.path!;
    final action = plan.workspaceAction!;
    final resume = action == WorkspacePowerAction.resume;
    final changed = <Map<String, Object?>>[];
    final skipped = <Map<String, Object?>>[];
    final failed = <Map<String, Object?>>[];
    bool approvalCurrent() => _clock().isBefore(plan.expiresAt);
    Future<String?> scopeChanged() async {
      if (!approvalCurrent()) return 'planExpired';
      if (await registry.directoryIdentity(path) != plan.directoryIdentity) {
        return 'ownerChanged';
      }
      return null;
    }

    final snapshots = _pausedWorkspaces[path] ?? {};
    for (final id in approved) {
      final row = plan.candidates[id]!;
      final kubernetes = row.data['engine'] == 'kubernetes';
      final expected = snapshots[id];
      try {
        final protection = await scopeChanged();
        if (protection != null ||
            (resume && !identical(expected?.resource, row))) {
          skipped.add({'id': id, 'reason': protection ?? 'snapshotChanged'});
          continue;
        }
        final result = kubernetes
            ? await plan.workspaceKubernetes!.changeKubernetesWorkspacePower(
                path,
                row.data,
                action,
                scopeChanged,
                approvalCurrent,
              )
            : await _changeDockerWorkspacePower(
                registry,
                plan,
                planId,
                row,
                scopeChanged,
                approvalCurrent,
              );
        if (result.saved case final saved?) {
          if (resume) {
            snapshots.remove(id);
          } else {
            snapshots[id] = (
              directoryIdentity: plan.directoryIdentity!,
              engineId: kubernetes ? null : plan.workspaceEngineId,
              resource: _Resource(saved),
            );
            _pausedWorkspaces[path] = snapshots;
          }
          changed.add(
            _workspaceCandidateForDisplay({
              ...saved,
              'action': row.data['action'],
            }),
          );
        } else if (result.failed) {
          failed.add({'id': id, 'error': result.reason});
        } else {
          skipped.add({'id': id, 'reason': result.reason});
        }
      } on GcmException catch (error) {
        failed.add({'id': id, 'error': error.code.name});
      } on Object {
        failed.add({'id': id, 'error': 'executionUnverified'});
      }
    }
    if (snapshots.isEmpty) _pausedWorkspaces.remove(path);
    return {
      'path': path,
      'planId': planId,
      'workspaceAction': action.name,
      'deleted': <String>[],
      'changed': changed,
      'skipped': skipped,
      'failed': failed,
    };
  }

  Future<({Map<String, Object?>? saved, String? reason, bool failed})>
  _changeDockerWorkspacePower(
    DirectoryRegistry registry,
    _CleanupPlan plan,
    String planId,
    _Resource row,
    Future<String?> Function() scopeChanged,
    bool Function() approvalCurrent,
  ) async {
    final path = plan.path!;
    final action = plan.workspaceAction!;
    final resume = action == WorkspacePowerAction.resume;
    Future<bool> verifyEngine() async =>
        plan.workspaceEngineId != null &&
        await _containers.readEngineId() == plan.workspaceEngineId;
    Future<String?> recheck() async {
      if (!await verifyEngine()) return 'engineChanged';
      final assessment = await _assessWorkspace(
        registry,
        path,
        executingPlan: planId,
        containersOnly: true,
        workspaceAction: action,
      );
      final current = assessment.candidates[row.id]?.data;
      if (current == null) return 'identityOrProtectionChanged';
      if (!_samePowerState(row.data, current)) return 'stateChanged';
      return await scopeChanged() ??
          (await verifyEngine() ? null : 'engineChanged');
    }

    final current = await _containers.inspectForCleanup(row.id);
    final raw = current?.rawConfiguration['docker'];
    final config = raw is Map ? raw['Config'] : null;
    final timeout = config is Map ? config['StopTimeout'] : null;
    final hasDrainUrl =
        current?.labels.containsKey(_workspaceDrainUrl) ?? false;
    final result = await _containers.changeWorkspaceContainerPower(
      row.id,
      name: row.reference,
      running: resume,
      verifyEngine: verifyEngine,
      stopTimeoutSeconds: timeout is int && timeout >= 0 ? timeout : 10,
      recheck: () async {
        final reason = await recheck();
        if (reason != null || resume) return reason;
        if (hasDrainUrl) {
          if (current == null ||
              !await _readWorkspaceDrain(
                current,
                initiate: true,
                beforePost: approvalCurrent,
              )) {
            return 'drainUnverified';
          }
          final changed = await recheck();
          if (changed != null) return changed;
          if (!await _readWorkspaceDrain(current, requireDrained: true)) {
            return 'drainUnverified';
          }
        }
        return await scopeChanged() ??
            (await verifyEngine() ? null : 'engineChanged');
      },
    );
    if (result.reason case final reason?) {
      return (
        saved: null,
        reason: reason,
        failed: const {
          'readbackUnavailable',
          'exitUnverified',
          'drainUnverified',
        }.contains(reason),
      );
    }
    final live = result.current!;
    final docker = live.rawConfiguration['docker'];
    final state = docker is Map ? docker['State'] : null;
    final started = state is Map ? state['StartedAt'] : null;
    final finished = ProjectCleanup._stoppedExit(live);
    if (state is! Map ||
        started is! String ||
        DateTime.tryParse(started) == null ||
        !(resume
            ? state['Running'] == true &&
                  state['Status'] == 'running' &&
                  started != row.data['startedAt']
            : finished != null &&
                  finished != row.data['finishedAt'] &&
                  state['ExitCode'] is int &&
                  started == row.data['startedAt'])) {
      return (saved: null, reason: 'readbackUnverified', failed: true);
    }
    return (
      saved: {
        ...row.data,
        'state': resume ? 'running' : 'stopped',
        'action': 'startContainer',
        'startedAt': started,
        'finishedAt': finished,
        if (!resume && state['ExitCode'] is int) 'exitCode': state['ExitCode'],
        'restartCount': docker is Map ? docker['RestartCount'] : null,
      },
      reason: null,
      failed: false,
    );
  }
}

bool _samePowerState(
  Map<String, Object?> expected,
  Map<String, Object?> live,
) => const [
  'identity',
  'reference',
  'targetId',
  'namespace',
  'namespaceUid',
  'generation',
  'specDigest',
  'desiredReplicas',
  'composeProject',
  'service',
  'sourceDigest',
  'startedAt',
  'finishedAt',
  'restartCount',
  'drainUrl',
].every((key) => expected[key] == live[key]);

List<String> _workspaceNetworkIds(Object? raw) {
  final settings = raw is Map ? raw['NetworkSettings'] : null;
  final networks = settings is Map ? settings['Networks'] : null;
  return [
    if (networks is Map)
      for (final attachment in networks.values.whereType<Map>())
        if (attachment['NetworkID'] case final String id
            when _isWorkspaceId(id))
          id,
  ];
}

Future<String> _composeSourceDigest(ComposeProjectInput source) async => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          for (final path in [...source.files, ...source.envFiles])
            [
              path,
              (await sha256.bind(File(path).openRead()).single).toString(),
            ],
        ]),
      ),
    )
    .toString();

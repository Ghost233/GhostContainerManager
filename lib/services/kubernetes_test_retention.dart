part of 'kubernetes_service.dart';

typedef _TestAttempt = ({
  KubernetesResource pod,
  Map<String, dynamic> raw,
  String created,
});

extension KubernetesTestRetention on KubernetesService {
  // Only work submitted or reconciled by an execution starts an observer.
  void _watchTest(
    KubernetesTestRun run, {
    int observationFailures = 0,
    int pollCount = 0,
  }) {
    _testObservers.remove(run.workspace)?.cancel();
    if (_disposed) return;
    final baseMs = testObservationInterval.inMilliseconds;
    final step = observationFailures > 0
        ? const [1, 2, 5, 15, 30, 60][observationFailures.clamp(0, 5)]
        : (baseMs >= 1000 ? const [1, 2, 5, 10, 15][pollCount.clamp(0, 4)] : 1);
    final delayMs = (baseMs * step).clamp(1, 60000);
    late final Timer timer;
    timer = Timer(Duration(milliseconds: delayMs), () async {
      if (_disposed) return;
      final registry = directoryRegistry!;
      var pending = true;
      var failures = 0;
      try {
        pending = await registry.withKubernetesWorkspaceLock(
          run.workspace,
          () async {
            if (_disposed || _testObservers[run.workspace] != timer) {
              return false;
            }
            final runs = await registry.kubernetesTestRuns(run.workspace);
            final current = runs.where((item) => !item.rejected).firstOrNull;
            if (current?.id != run.id) return false;
            return _read((session) async {
              if (session is! KubernetesTestDeleteSession) return false;
              return _advanceRetention(session, registry, current!, runs);
            });
          },
        );
      } on Object {
        // Keep stored cleanup intent, with bounded backoff on transient errors.
        failures = observationFailures + 1;
      }
      if (_disposed || _testObservers[run.workspace] != timer) return;
      _testObservers.remove(run.workspace);
      if (pending) {
        _watchTest(
          run,
          observationFailures: failures,
          pollCount: failures == 0 ? pollCount + 1 : pollCount,
        );
      } else {
        _notifyChanged();
      }
    });
    _testObservers[run.workspace] = timer;
  }

  Future<void> _resumeTestRetention(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    String workspace,
  ) async {
    final runs = await registry.kubernetesTestRuns(workspace);
    final current = runs.where((item) => !item.rejected).firstOrNull;
    if (current == null ||
        !current.finished ||
        current.targetId != session.target.id) {
      return;
    }
    try {
      if (await _advanceRetention(session, registry, current, runs)) {
        _watchTest(current);
      }
    } on GcmException {
      // An unverified result may remain while a new round is submitted.
    } on FormatException {
      // Malformed native data cannot authorize reclamation.
    }
  }

  Future<bool> _advanceRetention(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun current,
    List<KubernetesTestRun> runs,
  ) async {
    final observed = current.startupFailure == null
        ? await _observeTestJob(session, registry, current)
        : KubernetesWorkspaceTests._startupFailedStatus(current);
    if (observed.state == KubernetesTestState.cancelled) {
      final record = await registry.withKubernetesNamespaceLock(
        current.targetId,
        current.namespace,
        () => _cleanupCancelledTest(session, registry, observed.run),
      );
      return KubernetesTestCancellationOperations._cancelCleanupPending(record);
    }
    final job = observed._nativeJob;
    final singleCompletion =
        job != null && KubernetesWorkspaceTests._singleCompletion(job);
    if (observed.run.startupFailure != null ||
        observed.state == KubernetesTestState.failed) {
      final startup = await _reclaimStartupFailure(
        session,
        registry,
        observed.run,
        failedJob: observed.state == KubernetesTestState.failed ? job : null,
      );
      if (startup != null) {
        return startup == KubernetesTestCleanup.accepted ||
            startup == KubernetesTestCleanup.deleting;
      }
    }
    if (observed.state != KubernetesTestState.succeeded &&
        observed.state != KubernetesTestState.failed) {
      return true;
    }
    final attempts = await _testPods(session, observed.run, all: true);
    final result = singleCompletion
        ? KubernetesWorkspaceTests._finalAttempt(
            observed.state,
            attempts,
            observed.run.finalPodUid,
            observed._nativeFailedPods,
          )
        : null;
    if (singleCompletion &&
        (result == null ||
            result.pod.terminating ||
            !_retirablePod(result, observed.run))) {
      return result == null;
    }
    if (result != null && !_testProgramExecuted(result.raw)) {
      return observed.state == KubernetesTestState.failed;
    }
    if (result != null &&
        current.podUids != null &&
        current.podUids![result.pod.name] != result.pod.uid) {
      return false;
    }
    Future<bool> verifyReplacement() => result != null
        ? _verifyRetentionResult(session, observed.run, observed.state, result)
        : _verifyMultiCompletionResult(
            session,
            observed.run,
            observed.state,
            attempts,
          );
    if (!await verifyReplacement()) return true;
    await _verifyRetentionNamespace(session, registry, observed.run);
    final recorded = await registry.recordKubernetesTestSubmission(
      current.id,
      executed: result != null,
      finalPodUid: observed.state == KubernetesTestState.succeeded
          ? result?.pod.uid
          : null,
      podUids: _podIdentities(attempts),
    );
    var pending =
        result != null &&
        !recorded.keep &&
        (attempts.length > 1 || recorded.retryPodCleanup.isNotEmpty) &&
        await _retireRetryPods(
          session,
          registry,
          recorded,
          observed.state,
          result,
        );
    for (final older
        in runs.skipWhile((item) => item.id != current.id).skip(1)) {
      if (!older.finished ||
          older.targetId != current.targetId ||
          older.cleanup == KubernetesTestCleanup.gone ||
          older.jobUid == null) {
        continue;
      }
      if (older.cancellation == KubernetesTestCancellation.confirmed) {
        final record = await registry.withKubernetesNamespaceLock(
          older.targetId,
          older.namespace,
          () => _cleanupCancelledTest(session, registry, older),
        );
        pending |= KubernetesTestCancellationOperations._cancelCleanupPending(
          record,
        );
        continue;
      }
      if (older.startupFailure != null) {
        if (older.cleanup == KubernetesTestCleanup.accepted ||
            older.cleanup == KubernetesTestCleanup.deleting ||
            older.cleanup == KubernetesTestCleanup.unavailable) {
          final outcome = await _reclaimStartupFailure(
            session,
            registry,
            older,
          );
          pending |=
              outcome == KubernetesTestCleanup.accepted ||
              outcome == KubernetesTestCleanup.deleting;
        }
        continue;
      }
      if (!older.keep && !await verifyReplacement()) {
        return true;
      }
      final state = older.keep
          ? KubernetesTestCleanup.protected
          : await _retireTestRun(session, registry, older);
      await registry.recordKubernetesTestSubmission(older.id, cleanup: state);
      pending |=
          state == KubernetesTestCleanup.accepted ||
          state == KubernetesTestCleanup.deleting;
    }
    return pending;
  }

  Future<KubernetesTestCleanup?> _reclaimStartupFailure(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run, {
    Map<String, dynamic>? failedJob,
  }) async {
    if (run.startupFailure == null) {
      if (failedJob == null) return null;
      final attempts = await _testPods(session, run, all: true);
      final reason = _startupFailure(run, failedJob, attempts);
      if (reason == null) return null;
      await _verifyRetentionNamespace(session, registry, run);
      run = await registry.recordKubernetesTestSubmission(
        run.id,
        startupFailure: reason,
        podUids: _podIdentities(attempts),
        cleanup: run.keep
            ? KubernetesTestCleanup.protected
            : KubernetesTestCleanup.unavailable,
      );
    }
    final state = run.keep
        ? KubernetesTestCleanup.protected
        : await _retireTestRun(session, registry, run);
    await registry.recordKubernetesTestSubmission(run.id, cleanup: state);
    return state;
  }

  static bool _failedStartupJob(
    KubernetesTestRun run,
    Map<String, dynamic> job,
  ) {
    final status = _object(job['status'] ?? const <String, dynamic>{});
    final spec = _object(job['spec']);
    final uncounted = _object(
      status['uncountedTerminatedPods'] ?? const <String, dynamic>{},
    );
    return !run.executed &&
        _terminalJob(run, job) == KubernetesTestState.failed &&
        (spec['managedBy'] ?? 'kubernetes.io/job-controller') ==
            'kubernetes.io/job-controller' &&
        (status['active'] ?? 0) == 0 &&
        (status['terminating'] ?? 0) == 0 &&
        (status['succeeded'] ?? 0) == 0 &&
        uncounted.values.every((value) => _array(value).isEmpty);
  }

  static String? _startupFailure(
    KubernetesTestRun run,
    Map<String, dynamic> job,
    List<_TestAttempt> attempts,
  ) {
    if (!_failedStartupJob(run, job) ||
        attempts.isEmpty ||
        attempts.length != _object(job['status'])['failed']) {
      return null;
    }
    final reasons = <String>{};
    for (final attempt in attempts) {
      final reason = _neverStartedReason(attempt.raw);
      if (attempt.pod.phase != 'Failed' ||
          attempt.pod.terminating ||
          reason == null) {
        return null;
      }
      reasons.add(reason);
    }
    final condition = _array(_object(job['status'])['conditions'])
        .map(_object)
        .firstWhere(
          (entry) => entry['type'] == 'Failed' && entry['status'] == 'True',
        );
    return [?_diagnostic(condition), ...reasons].join('\n');
  }

  static String? _neverStartedReason(Map<String, dynamic> pod) {
    final spec = _object(pod['spec'] ?? const <String, dynamic>{});
    final status = _object(pod['status']);
    final containers = _array(spec['containers'] ?? const []);
    final statuses = _array(status['containerStatuses'] ?? const [])
        .map(_object)
        .toList();
    if (containers.isEmpty || statuses.length != containers.length) return null;
    final reasons = <String>{};
    for (final entry in containers) {
      final name = _text(_object(entry)['name']);
      final container = statuses
          .where((entry) => entry['name'] == name)
          .singleOrNull;
      if (container == null ||
          container['restartCount'] != 0 ||
          container['started'] == true ||
          _object(container['lastState'] ?? const <String, dynamic>{})
              .isNotEmpty) {
        return null;
      }
      final state = _object(container['state']);
      if (state.length != 1) return null;
      final reason = switch (state) {
        {'waiting': final Map<String, dynamic> waiting}
            when _optionalText(container['containerID']) == null =>
          switch (waiting['reason']) {
            'ErrImagePull' ||
            'ImagePullBackOff' ||
            'ErrImageNeverPull' ||
            'CreateContainerConfigError' ||
            'CreateContainerError' ||
            'InvalidImageName' => _diagnostic(waiting),
            'PodInitializing' => _failedInitReason(status),
            _ => null,
          },
        {'terminated': final Map<String, dynamic> termination}
            when termination['reason'] == 'StartError' &&
                (termination['startedAt'] == null ||
                    termination['startedAt'] == '0001-01-01T00:00:00Z') =>
          _diagnostic(termination),
        _ => null,
      };
      if (reason == null) return null;
      reasons.add('$name: $reason');
    }
    return reasons.join('\n');
  }

  static String? _failedInitReason(Map<String, dynamic> status) {
    for (final item in _array(status['initContainerStatuses'] ?? const [])) {
      final container = _object(item);
      final state = _object(container['state']);
      if (state['terminated'] case final Map<String, dynamic> terminated
          when terminated['exitCode'] is int && terminated['exitCode'] != 0) {
        return [
          '初始化容器 ${_text(container['name'])}（退出码 ${terminated['exitCode']}）',
          ?_diagnostic(terminated),
        ].join(' · ');
      }
    }
    return null;
  }

  static String? _diagnostic(Map<String, dynamic> status) {
    final parts = [
      ?_optionalText(status['reason']),
      ?_optionalText(status['message']),
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  static bool _testProgramExecuted(Map<String, dynamic> pod) {
    final spec = _object(pod['spec'] ?? const <String, dynamic>{});
    final status = _object(pod['status']);
    final names = _array(spec['containers'] ?? const [])
        .map((entry) => _text(_object(entry)['name']))
        .toSet();
    return _array(status['containerStatuses'] ?? const []).any((entry) {
      final container = _object(entry);
      if (!names.contains(container['name'])) return false;
      for (final key in ['state', 'lastState']) {
        final state = _object(container[key] ?? const <String, dynamic>{});
        final terminated = state['terminated'];
        if (terminated == null) continue;
        final termination = _object(terminated);
        final start = DateTime.tryParse(
          _optionalText(termination['startedAt']) ?? '',
        );
        final end = DateTime.tryParse(
          _optionalText(termination['finishedAt']) ?? '',
        );
        if (start != null &&
            start.year > 1 &&
            end != null &&
            !end.isBefore(start) &&
            _optionalText(termination['containerID']) != null &&
            termination['exitCode'] is int &&
            !const {
              'StartError',
              'ContainerCannotRun',
              'ContainerStatusUnknown',
              'RunContainerError',
            }.contains(termination['reason'])) {
          return true;
        }
      }
      return false;
    });
  }

  static Map<String, String> _podIdentities(List<_TestAttempt> attempts) => {
    for (final attempt in attempts) attempt.pod.name: attempt.pod.uid,
  };

  Future<bool> _retireRetryPods(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
    KubernetesTestState state,
    _TestAttempt result,
  ) => registry.withKubernetesNamespaceLock(
    run.targetId,
    run.namespace,
    () async {
      final attempts = await _testPods(session, run, all: true);
      final current = KubernetesWorkspaceTests._finalAttempt(state, attempts);
      if (current?.pod.uid != result.pod.uid ||
          attempts.any(
            (entry) =>
                entry.pod.phase != 'Failed' && entry.pod.uid != result.pod.uid,
          )) {
        return false;
      }
      final known = run.podUids!;
      final present = _podIdentities(attempts);
      final outcomes = <String, KubernetesTestCleanup>{
        for (final entry in run.retryPodCleanup.entries)
          if (known[entry.key] != present[entry.key] &&
              (entry.value == KubernetesTestCleanup.accepted ||
                  entry.value == KubernetesTestCleanup.deleting ||
                  entry.value == KubernetesTestCleanup.unavailable))
            entry.key: KubernetesTestCleanup.gone,
      };
      final candidates = attempts.where(
        (entry) =>
            entry.pod.uid != result.pod.uid &&
            known[entry.pod.name] == entry.pod.uid,
      );
      for (final candidate in candidates) {
        final pod = candidate.pod;
        outcomes[pod.name] = await _retireRetryPod(
          session,
          registry,
          run,
          state,
          candidate,
          result,
          attempts.length,
        );
        await registry.recordKubernetesTestSubmission(
          run.id,
          retryPodCleanup: {pod.name: outcomes[pod.name]!},
        );
      }
      await registry.recordKubernetesTestSubmission(
        run.id,
        retryPodCleanup: outcomes,
      );
      return outcomes.values.any(
        (state) =>
            state == KubernetesTestCleanup.accepted ||
            state == KubernetesTestCleanup.deleting,
      );
    },
  );

  Future<KubernetesTestCleanup> _retireRetryPod(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
    KubernetesTestState state,
    _TestAttempt candidate,
    _TestAttempt result,
    int attemptCount,
  ) async {
    if (!KubernetesWorkspaceTests._createdBefore(candidate, result)) {
      return KubernetesTestCleanup.protected;
    }
    final pod = candidate.pod;
    final path = _testPodPath(run, pod);
    try {
      final raw = await _currentRetirablePod(session, run, path, pod);
      if (raw == null) return KubernetesTestCleanup.gone;
      if (_object(raw['status'])['phase'] != 'Failed' ||
          _object(raw['metadata'])['creationTimestamp'] != candidate.created ||
          !await _verifyRetentionResult(
            session,
            run,
            state,
            result,
            retryAttemptCount: attemptCount,
          )) {
        return KubernetesTestCleanup.protected;
      }
      // Keep the verified final identity and track an interrupted DELETE.
      await registry.recordKubernetesTestSubmission(
        run.id,
        finalPodUid: result.pod.uid,
        retryPodCleanup: {pod.name: KubernetesTestCleanup.unavailable},
      );
      return await _deleteTestObject(session, registry, run, path, raw);
    } on GcmException catch (error) {
      return error.code == GcmErrorCode.conflict
          ? KubernetesTestCleanup.protected
          : KubernetesTestCleanup.unavailable;
    } on FormatException {
      return KubernetesTestCleanup.unavailable;
    }
  }

  static String _testPodPath(KubernetesTestRun run, KubernetesResource pod) =>
      '/api/v1/namespaces/${run.namespace}/pods/${Uri.encodeComponent(pod.name)}';

  Future<KubernetesTestCleanup> _retireTestRun(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    var progress = run.cleanup;
    try {
      return await registry.withKubernetesNamespaceLock(
        run.targetId,
        run.namespace,
        () async {
          await _verifyRetentionNamespace(session, registry, run);
          final jobPath =
              '${KubernetesWorkspaceTests._jobCollection(run)}/${run.jobName}';
          final raw = await KubernetesService._getIfPresent(session, jobPath);
          final job =
              raw != null && _object(raw['metadata'])['uid'] == run.jobUid
              ? raw
              : null;
          if (job == null &&
              run.finalPodUid == null &&
              run.startupFailure == null) {
            final attempts = await _testPods(
              session,
              run,
              all: true,
              includeRecordedOrphans: true,
            );
            return attempts.isEmpty
                ? KubernetesTestCleanup.gone
                : KubernetesTestCleanup.protected;
          }
          if (job != null &&
              _object(job['metadata'])['deletionTimestamp'] != null) {
            return KubernetesTestCleanup.deleting;
          }
          final state = job == null ? null : _terminalJob(run, job);
          final startup = run.startupFailure != null;
          final multi =
              job != null && !KubernetesWorkspaceTests._singleCompletion(job);
          if (job != null &&
              (state == null ||
                  (multi && !_stoppedMultiCompletion(job)) ||
                  (startup && !_failedStartupJob(run, job)))) {
            return KubernetesTestCleanup.protected;
          }
          final attempts = await _testPods(
            session,
            run,
            all: true,
            includeRecordedOrphans: job == null || startup,
          );
          // A deleted Job cannot establish a test result. An orphan can only
          // be reclaimed using the execution and Pod identities already recorded.
          if (job == null && attempts.isEmpty) {
            return KubernetesTestCleanup.gone;
          }
          if (startup && job == null) return KubernetesTestCleanup.protected;
          var known = run.podUids;
          final resuming =
              progress == KubernetesTestCleanup.accepted ||
              progress == KubernetesTestCleanup.deleting;
          if (multi &&
              !startup &&
              !resuming &&
              !_completeMultiCompletionResult(run, job, attempts)) {
            return KubernetesTestCleanup.protected;
          }
          if (multi && !startup && known == null) {
            if (resuming) return KubernetesTestCleanup.protected;
            final recorded = await registry.recordKubernetesTestSubmission(
              run.id,
              podUids: _podIdentities(attempts),
            );
            known = recorded.podUids;
          } else if (!multi && !run.executed && !startup) {
            if (job == null || state == null) {
              return KubernetesTestCleanup.protected;
            }
            final result = KubernetesWorkspaceTests._finalAttempt(
              state,
              attempts,
              run.finalPodUid,
              switch (_object(job['status'])['failed']) {
                final int count => count,
                _ => null,
              },
            );
            if (result == null ||
                result.pod.terminating ||
                !_retirablePod(result, run) ||
                !_testProgramExecuted(result.raw)) {
              return KubernetesTestCleanup.protected;
            }
            final recorded = await registry.recordKubernetesTestSubmission(
              run.id,
              executed: true,
              podUids: _podIdentities(attempts),
            );
            known = recorded.podUids;
          }
          if (known == null ||
              (multi && !resuming && attempts.length != known.length) ||
              attempts.any(
                (entry) =>
                    known![entry.pod.name] != entry.pod.uid ||
                    (startup && _neverStartedReason(entry.raw) == null) ||
                    !_retirablePod(entry, run, allowOrphan: job == null),
              )) {
            return KubernetesTestCleanup.protected;
          }
          if (multi && attempts.any((entry) => entry.pod.terminating)) {
            return KubernetesTestCleanup.deleting;
          }
          if (multi && resuming) {
            final visible = _podIdentities(attempts);
            for (final name in known.keys.where(
              (name) => !visible.containsKey(name),
            )) {
              final path =
                  '/api/v1/namespaces/${run.namespace}/pods/${Uri.encodeComponent(name)}';
              if (await KubernetesService._getIfPresent(session, path) !=
                  null) {
                return KubernetesTestCleanup.protected;
              }
            }
          }
          final candidates = <String, Map<String, dynamic>>{};
          for (final attempt in attempts) {
            final path = _testPodPath(run, attempt.pod);
            final pod = await _currentRetirablePod(
              session,
              run,
              path,
              attempt.pod,
              allowOrphan: job == null,
            );
            if (pod == null && multi && !resuming) {
              return KubernetesTestCleanup.protected;
            }
            if (pod != null) {
              if (startup && _neverStartedReason(pod) == null) {
                return KubernetesTestCleanup.protected;
              }
              candidates[path] = pod;
            }
          }
          if ((startup || multi) && candidates.isNotEmpty) {
            final latest = await KubernetesService._getIfPresent(
              session,
              jobPath,
            );
            if (latest == null ||
                (startup && !_failedStartupJob(run, latest)) ||
                (multi &&
                    (!_stoppedMultiCompletion(latest) ||
                        _terminalJob(run, latest) != state ||
                        _text(_object(latest['metadata'])['resourceVersion']) !=
                            _text(
                              _object(job['metadata'])['resourceVersion'],
                            )))) {
              return KubernetesTestCleanup.protected;
            }
            if (multi && !resuming) {
              progress = (await registry.recordKubernetesTestSubmission(
                run.id,
                cleanup: KubernetesTestCleanup.accepted,
              )).cleanup;
            }
          }
          for (final candidate in candidates.entries) {
            if (multi) {
              final latest = await KubernetesService._getIfPresent(
                session,
                jobPath,
              );
              if (latest == null ||
                  !_stoppedMultiCompletion(latest) ||
                  _terminalJob(run, latest) != state ||
                  _text(_object(latest['metadata'])['resourceVersion']) !=
                      _text(_object(job['metadata'])['resourceVersion'])) {
                return KubernetesTestCleanup.protected;
              }
            }
            final outcome = await _deleteTestObject(
              session,
              registry,
              run,
              candidate.key,
              candidate.value,
            );
            if (outcome != KubernetesTestCleanup.gone) return outcome;
          }
          if (job == null) return KubernetesTestCleanup.gone;
          final current = await KubernetesService._getIfPresent(
            session,
            jobPath,
          );
          if (current == null ||
              _object(current['metadata'])['uid'] != run.jobUid) {
            return startup &&
                    (await _testPods(
                      session,
                      run,
                      all: true,
                      includeRecordedOrphans: true,
                    )).isNotEmpty
                ? KubernetesTestCleanup.protected
                : KubernetesTestCleanup.gone;
          }
          if (_terminalJob(run, current) == null ||
              (multi && !_stoppedMultiCompletion(current)) ||
              (startup && !_failedStartupJob(run, current)) ||
              (await _testPods(
                session,
                run,
                all: true,
                includeRecordedOrphans: startup,
              )).isNotEmpty) {
            return KubernetesTestCleanup.protected;
          }
          return _deleteTestObject(session, registry, run, jobPath, current);
        },
      );
    } on GcmException catch (error) {
      if ((error.code == GcmErrorCode.timeout ||
              error.code == GcmErrorCode.runtimeUnavailable) &&
          (progress == KubernetesTestCleanup.accepted ||
              progress == KubernetesTestCleanup.deleting)) {
        rethrow;
      }
      return error.code == GcmErrorCode.conflict ||
              error.code == GcmErrorCode.permissionDenied
          ? KubernetesTestCleanup.protected
          : KubernetesTestCleanup.unavailable;
    } on FormatException {
      if (progress == KubernetesTestCleanup.accepted ||
          progress == KubernetesTestCleanup.deleting) {
        rethrow;
      }
      return KubernetesTestCleanup.protected;
    }
  }

  Future<bool> _verifyMultiCompletionResult(
    KubernetesReadSession session,
    KubernetesTestRun run,
    KubernetesTestState state,
    List<_TestAttempt> attempts,
  ) async {
    final path =
        '${KubernetesWorkspaceTests._jobCollection(run)}/${run.jobName}';
    final raw = await KubernetesService._getIfPresent(session, path);
    if (raw == null || _terminalJob(run, raw) != state) return false;
    if (!_stoppedMultiCompletion(raw)) return false;
    final version = _text(_object(raw['metadata'])['resourceVersion']);
    final current = await _testPods(session, run, all: true);
    final latest = await KubernetesService._getIfPresent(session, path);
    if (latest == null ||
        _terminalJob(run, latest) != state ||
        _text(_object(latest['metadata'])['resourceVersion']) != version) {
      return false;
    }
    final expected = _podIdentities(attempts);
    return (run.podUids == null ||
            _samePodIdentities(run.podUids!, expected)) &&
        _samePodIdentities(expected, _podIdentities(current)) &&
        _completeMultiCompletionResult(run, latest, current);
  }

  static bool _samePodIdentities(
    Map<String, String> a,
    Map<String, String> b,
  ) =>
      a.length == b.length &&
      a.entries.every((entry) => b[entry.key] == entry.value);

  static bool _stoppedMultiCompletion(Map<String, dynamic> job) {
    final spec = _object(job['spec']);
    final status = _object(job['status']);
    final uncounted = _object(
      status['uncountedTerminatedPods'] ?? const <String, dynamic>{},
    );
    return spec['completions'] is int &&
        spec['completions'] > 1 &&
        (spec['parallelism'] ?? 1) == 1 &&
        (spec['completionMode'] ?? 'NonIndexed') == 'NonIndexed' &&
        (spec['managedBy'] ?? 'kubernetes.io/job-controller') ==
            'kubernetes.io/job-controller' &&
        _object(job['metadata'])['deletionTimestamp'] == null &&
        (status['active'] ?? 0) == 0 &&
        (status['terminating'] ?? 0) == 0 &&
        uncounted.values.every((value) => _array(value).isEmpty) &&
        (KubernetesService._condition(status, 'Complete') == true) !=
            (KubernetesService._condition(status, 'Failed') == true);
  }

  static bool _completeMultiCompletionResult(
    KubernetesTestRun run,
    Map<String, dynamic> job,
    List<_TestAttempt> attempts,
  ) {
    if (!_stoppedMultiCompletion(job) || _terminalJob(run, job) == null) {
      return false;
    }
    final status = _object(job['status']);
    final succeeded = attempts
        .where((entry) => entry.pod.phase == 'Succeeded')
        .length;
    final failed = attempts
        .where((entry) => entry.pod.phase == 'Failed')
        .length;
    return (status['succeeded'] ?? 0) == succeeded &&
        (status['failed'] ?? 0) == failed &&
        (KubernetesService._condition(status, 'Complete') != true ||
            succeeded == _object(job['spec'])['completions']) &&
        attempts.length == succeeded + failed &&
        _podIdentities(attempts).length == attempts.length &&
        attempts.map((entry) => entry.pod.uid).toSet().length ==
            attempts.length &&
        attempts.every(
          (entry) => !entry.pod.terminating && _retirablePod(entry, run),
        ) &&
        attempts.any((entry) => _testProgramExecuted(entry.raw));
  }

  Future<bool> _verifyRetentionResult(
    KubernetesReadSession session,
    KubernetesTestRun run,
    KubernetesTestState state,
    _TestAttempt expected, {
    int? retryAttemptCount,
  }) async {
    final raw = await KubernetesService._getIfPresent(
      session,
      '${KubernetesWorkspaceTests._jobCollection(run)}/${run.jobName}',
    );
    if (raw == null ||
        _object(raw['metadata'])['deletionTimestamp'] != null ||
        !KubernetesWorkspaceTests._singleCompletion(raw) ||
        _terminalJob(run, raw) != state) {
      return false;
    }
    if (retryAttemptCount != null) {
      final spec = _object(raw['spec']);
      final status = _object(raw['status']);
      if ((spec['managedBy'] ?? 'kubernetes.io/job-controller') !=
              'kubernetes.io/job-controller' ||
          (status['active'] ?? 0) != 0 ||
          (status['terminating'] ?? 0) != 0 ||
          (KubernetesService._condition(status, 'Complete') == true &&
              KubernetesService._condition(status, 'Failed') == true)) {
        return false;
      }
      if (state == KubernetesTestState.failed &&
          run.finalPodUid == null &&
          status['failed'] != retryAttemptCount) {
        return false;
      }
    }
    final path = _testPodPath(run, expected.pod);
    final pod = await KubernetesService._getIfPresent(session, path);
    if (pod == null) return false;
    final current = KubernetesService._resource(
      KubernetesKind.pod,
      run.namespace,
      pod,
    );
    return current.uid == expected.pod.uid &&
        current.name == expected.pod.name &&
        current.phase == expected.pod.phase &&
        (retryAttemptCount == null ||
            _object(pod['metadata'])['creationTimestamp'] ==
                expected.created) &&
        !current.terminating &&
        KubernetesWorkspaceTests._ownedByRun(current, run) &&
        _retirablePod((pod: current, raw: pod, created: ''), run) &&
        _testProgramExecuted(pod);
  }

  static KubernetesTestState? _terminalJob(
    KubernetesTestRun run,
    Map<String, dynamic> raw,
  ) {
    if (KubernetesWorkspaceTests._checkedJob(run, raw).owners.isNotEmpty) {
      return null;
    }
    final status = _object(raw['status'] ?? const <String, dynamic>{});
    if (KubernetesService._condition(status, 'Complete') == true) {
      return KubernetesTestState.succeeded;
    }
    if (KubernetesService._condition(status, 'Failed') == true) {
      return KubernetesTestState.failed;
    }
    return null;
  }

  static bool _matchesRecordedPod(
    KubernetesTestRun run,
    String name,
    String uid,
    Map<String, dynamic> raw,
  ) {
    final label = _podRunLabel(raw);
    return run.executed &&
        run.podUids?[name] == uid &&
        (label == null || label == run.id);
  }

  static Object? _podRunLabel(Map<String, dynamic> raw) => _object(
    _object(raw['metadata'])['labels'] ?? const <String, dynamic>{},
  )[KubernetesTestRun.label];

  static bool _matchesPodController(
    List<KubernetesOwnerReference> owners,
    KubernetesTestRun run,
    Map<String, dynamic> raw, {
    required bool allowOrphan,
  }) => switch (owners) {
    [final owner] => KubernetesWorkspaceTests._isRunController(owner, run),
    [] => allowOrphan && _podRunLabel(raw) == run.id,
    _ => false,
  };

  static bool _retirablePod(
    _TestAttempt entry,
    KubernetesTestRun run, {
    bool allowOrphan = false,
  }) =>
      (entry.pod.phase == 'Succeeded' || entry.pod.phase == 'Failed') &&
      _matchesPodController(
        entry.pod.owners,
        run,
        entry.raw,
        allowOrphan: allowOrphan,
      ) &&
      (_podRunLabel(entry.raw) == run.id ||
          _matchesRecordedPod(run, entry.pod.name, entry.pod.uid, entry.raw));

  Future<Map<String, dynamic>?> _currentRetirablePod(
    KubernetesTestDeleteSession session,
    KubernetesTestRun run,
    String path,
    KubernetesResource previous, {
    bool allowOrphan = false,
  }) async {
    final raw = await KubernetesService._getIfPresent(session, path);
    if (raw == null || _object(raw['metadata'])['uid'] != previous.uid) {
      return null;
    }
    final pod = KubernetesService._resource(
      KubernetesKind.pod,
      run.namespace,
      raw,
    );
    if (pod.name != previous.name ||
        !_retirablePod(
          (pod: pod, raw: raw, created: ''),
          run,
          allowOrphan: allowOrphan,
        )) {
      throw const GcmException(GcmErrorCode.conflict, '测试 Pod 身份或状态已变更。');
    }
    final services = await KubernetesService._list(
      session,
      '/api/v1/namespaces/${run.namespace}/services',
    );
    _verifyTestPodProtection(raw, services);
    return raw;
  }

  static void _verifyTestPodProtection(
    Map<String, dynamic> raw,
    List<Map<String, dynamic>> services,
  ) {
    final spec = _object(raw['spec'] ?? const <String, dynamic>{});
    if (_array(spec['volumes'] ?? const [])
        .any((volume) => _object(volume)['ephemeral'] != null)) {
      throw const GcmException(
        GcmErrorCode.conflict,
        '测试 Pod 持有随 Pod 删除的临时数据卷。',
      );
    }
    final labels = _object(
      _object(raw['metadata'])['labels'] ?? const <String, dynamic>{},
    );
    for (final service in services) {
      final spec = _object(service['spec']);
      final selector = _object(spec['selector'] ?? const <String, dynamic>{});
      if (selector.isNotEmpty &&
          selector.entries.every((entry) => labels[entry.key] == entry.value)) {
        throw const GcmException(GcmErrorCode.conflict, '测试 Pod 被工作区服务引用。');
      }
    }
  }

  Future<KubernetesTestCleanup> _deleteTestObject(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
    String path,
    Map<String, dynamic> raw,
  ) async {
    final metadata = _object(raw['metadata']);
    final uid = _text(metadata['uid']);
    await _verifyRetentionNamespace(session, registry, run);
    if (metadata['deletionTimestamp'] != null) {
      return KubernetesTestCleanup.deleting;
    }
    try {
      await session.deleteTestObject(
        path,
        uid,
        _optionalText(metadata['resourceVersion']),
      );
    } on GcmException catch (error) {
      if (error.code != GcmErrorCode.notFound &&
          error.code != GcmErrorCode.conflict) {
        rethrow;
      }
      final existing = await KubernetesService._getIfPresent(session, path);
      if (existing == null || _object(existing['metadata'])['uid'] != uid) {
        return KubernetesTestCleanup.gone;
      }
      rethrow;
    }
    return KubernetesTestCleanup.accepted;
  }

  Future<void> _verifyRetentionNamespace(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    await _verifyTestNamespace(session, registry, run);
    final ownership = await lookupOwnership?.call(
      run.targetId,
      run.namespaceUid,
    );
    if (ownership?.kind == KubernetesOwnershipKind.public ||
        ownership?.kind == KubernetesOwnershipKind.system) {
      throw KubernetesService._namespaceProtected;
    }
  }
}

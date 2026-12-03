part of 'kubernetes_service.dart';

extension KubernetesTestCancellationOperations on KubernetesService {
  static const annotation = 'io.ghostcontainermanager.test-cancellation';

  Future<KubernetesTestStatus> cancelWorkspaceTest({
    required String directory,
    required String runId,
  }) async {
    final (registry, selected) = await _findTestRun(directory, runId);
    return registry.withKubernetesWorkspaceLock(selected.workspace, () async {
      final current = (await registry.kubernetesTestRuns(selected.workspace))
          .where((run) => !run.rejected)
          .firstOrNull;
      if (current?.id != selected.id ||
          await KubernetesService._canonicalWorkspace(registry, directory) !=
              selected.workspace) {
        throw const GcmException(GcmErrorCode.conflict, '只能取消当前工作区最近一轮已提交的测试。');
      }
      var run = current!;
      String? reason;
      try {
        return await _read((session) async {
          if (session is! KubernetesTestStopSession) {
            throw KubernetesService._writeUnavailable;
          }
          return registry.withKubernetesNamespaceLock(
            run.targetId,
            run.namespace,
            () async {
              final observed = await _observeTestJob(session, registry, run);
              run = observed.run;
              if (observed.state == KubernetesTestState.cancelled) {
                run = await _cleanupCancelledTest(session, registry, run);
                return run.keep
                    ? _cancelledTestWithPods(session, registry, run)
                    : _cancelledStatus(run);
              }
              if (observed.state != KubernetesTestState.running &&
                  observed.state !=
                      KubernetesTestState.cancellationUnconfirmed) {
                return _testStatus(session, registry, run);
              }
              final path = _cancelJobPath(run);
              final raw = await session.get(path);
              final native = _object(
                raw['status'] ?? const <String, dynamic>{},
              );
              if (KubernetesService._condition(native, 'Complete') == true ||
                  KubernetesService._condition(native, 'Failed') == true) {
                return _testStatus(session, registry, run);
              }
              final job = KubernetesWorkspaceTests._checkedJob(run, raw);
              final metadata = _object(raw['metadata']);
              if (job.owners.isNotEmpty || job.terminating || run.finished) {
                throw const GcmException(
                  GcmErrorCode.conflict,
                  '测试 Job 当前不可停止。',
                );
              }
              if (!_suspensionRequested(run, raw)) {
                await _verifyStopProtection(session, run, raw);
                final version = _text(metadata['resourceVersion']);
                await _verifyRetentionNamespace(session, registry, run);
                run = await registry.recordKubernetesTestSubmission(
                  run.id,
                  cancellation: KubernetesTestCancellation.requested,
                );
                try {
                  await session.suspendTestJob(path, job.uid, version, run.id);
                } on GcmException catch (error) {
                  if (error.code != GcmErrorCode.conflict) rethrow;
                  final latest = await _testStatus(session, registry, run);
                  run = latest.run;
                  if (run.finished &&
                      latest.state != KubernetesTestState.cancelled) {
                    return latest;
                  }
                  return _cancellationUnconfirmed(run, error.message);
                }
              }
              final stopped = await _observeTestJob(session, registry, run);
              run = stopped.run;
              if (stopped.state == KubernetesTestState.cancelled) {
                run = await _cleanupCancelledTest(session, registry, run);
                return run.keep
                    ? _cancelledTestWithPods(session, registry, run)
                    : _cancelledStatus(run);
              }
              return stopped.state == KubernetesTestState.running
                  ? _cancellationUnconfirmed(run)
                  : stopped;
            },
          );
        });
      } on GcmException catch (error) {
        reason = error.message;
      } on FormatException {
        reason = '无法解析原生测试状态。';
      } on FileSystemException {
        reason = '暂时无法读取测试轮次记录。';
      } finally {
        if (run.cancellation != null && !run.finished) _watchTest(run);
        if (run.cancellation == KubernetesTestCancellation.confirmed &&
            _cancelCleanupPending(run)) {
          _watchTest(run);
        }
      }
      return KubernetesWorkspaceTests._testStatusUnavailable(run, reason);
    });
  }

  Future<void> _verifyStopProtection(
    KubernetesReadSession session,
    KubernetesTestRun run,
    Map<String, dynamic> raw,
  ) async {
    final spec = _object(raw['spec']);
    if ((spec['managedBy'] ?? 'kubernetes.io/job-controller') !=
        'kubernetes.io/job-controller') {
      throw const GcmException(GcmErrorCode.conflict, '测试 Job 控制器已变更。');
    }
    final template = _object(spec['template']);
    final services = await KubernetesService._list(
      session,
      '/api/v1/namespaces/${run.namespace}/services',
    );
    KubernetesTestRetention._verifyTestPodProtection(template, services);
    for (final attempt in await _testPods(session, run, all: true)) {
      if (!KubernetesTestRetention._matchesPodController(
            attempt.pod.owners,
            run,
            attempt.raw,
            allowOrphan: false,
          ) ||
          KubernetesTestRetention._podRunLabel(attempt.raw) != run.id) {
        throw const GcmException(GcmErrorCode.conflict, '测试 Pod 身份已变更。');
      }
      KubernetesTestRetention._verifyTestPodProtection(attempt.raw, services);
    }
  }

  static bool _suspensionRequested(
    KubernetesTestRun run,
    Map<String, dynamic> raw,
  ) =>
      _object(raw['spec'])['suspend'] == true &&
      _object(
            _object(raw['metadata'])['annotations'] ??
                const <String, dynamic>{},
          )[annotation] ==
          run.id;

  Future<KubernetesTestStatus> _observeCancellation(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
    Map<String, dynamic> raw,
    KubernetesResource job,
    Map<String, dynamic> native,
    bool stopped,
  ) async {
    if (!stopped ||
        job.terminating ||
        job.owners.isNotEmpty ||
        !_suspensionRequested(run, raw) ||
        KubernetesService._condition(native, 'Suspended') != true) {
      return _cancellationUnconfirmed(run);
    }
    final pods = await _testPods(session, run, all: true);
    if (pods.any(
      (attempt) =>
          attempt.pod.terminating ||
          (attempt.pod.phase != 'Succeeded' && attempt.pod.phase != 'Failed'),
    )) {
      return _cancellationUnconfirmed(run);
    }
    await _verifyTestNamespace(session, registry, run);
    final latest = await session.get(_cancelJobPath(run));
    final current = KubernetesWorkspaceTests._checkedJob(run, latest);
    if (_text(_object(latest['metadata'])['resourceVersion']) !=
            _text(_object(raw['metadata'])['resourceVersion']) ||
        current.terminating ||
        !_suspensionRequested(run, latest)) {
      return _cancellationUnconfirmed(run);
    }
    final recorded = await registry.recordKubernetesTestSubmission(
      run.id,
      cancellation: KubernetesTestCancellation.confirmed,
      finished: true,
      podUids: KubernetesTestRetention._podIdentities(pods),
      cleanup: run.keep
          ? KubernetesTestCleanup.protected
          : KubernetesTestCleanup.unavailable,
    );
    return _cancelledStatus(recorded);
  }

  Future<KubernetesTestRun> _cleanupCancelledTest(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    if (run.keep || !_cancelCleanupPending(run)) return run;
    var cleanup = KubernetesTestCleanup.unavailable;
    try {
      cleanup = await _deleteCancelledTest(session, registry, run);
    } on GcmException catch (error) {
      if (error.code == GcmErrorCode.conflict) {
        cleanup = KubernetesTestCleanup.protected;
      }
    } on FormatException {
      // Incomplete native data cannot authorize cleanup.
    }
    return registry.recordKubernetesTestSubmission(run.id, cleanup: cleanup);
  }

  Future<KubernetesTestCleanup> _deleteCancelledTest(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    await _verifyRetentionNamespace(session, registry, run);
    final path = _cancelJobPath(run);
    final raw = await KubernetesService._getIfPresent(session, path);
    final job = raw != null && _object(raw['metadata'])['uid'] == run.jobUid
        ? raw
        : null;
    if (job != null) {
      final resource = KubernetesWorkspaceTests._checkedJob(run, job);
      if (resource.terminating) {
        return KubernetesTestCleanup.deleting;
      }
      final status = _object(job['status'] ?? const <String, dynamic>{});
      if (resource.owners.isNotEmpty ||
          !_suspensionRequested(run, job) ||
          KubernetesTestRetention._terminalJob(run, job) != null ||
          (status['active'] ?? 0) != 0 ||
          (status['terminating'] ?? 0) != 0 ||
          KubernetesService._condition(status, 'Suspended') != true) {
        return KubernetesTestCleanup.protected;
      }
    }
    final pods = await _testPods(
      session,
      run,
      all: true,
      includeRecordedOrphans: true,
    );
    if (pods.any(
      (entry) =>
          entry.pod.terminating ||
          !KubernetesTestRetention._retirablePod(
            entry,
            run,
            allowOrphan: job == null,
          ) ||
          run.podUids?[entry.pod.name] != entry.pod.uid,
    )) {
      return pods.any(
            (entry) =>
                entry.pod.terminating &&
                run.podUids?[entry.pod.name] == entry.pod.uid,
          )
          ? KubernetesTestCleanup.deleting
          : KubernetesTestCleanup.protected;
    }
    final jobVersion = job == null
        ? null
        : _text(_object(job['metadata'])['resourceVersion']);
    for (final entry in pods) {
      final podPath = KubernetesTestRetention._testPodPath(run, entry.pod);
      final current = await _currentRetirablePod(
        session,
        run,
        podPath,
        entry.pod,
        allowOrphan: job == null,
      );
      if (current == null) continue;
      if (jobVersion != null) {
        final latest = await session.get(path);
        KubernetesWorkspaceTests._checkedJob(run, latest);
        if (_text(_object(latest['metadata'])['resourceVersion']) !=
            jobVersion) {
          return KubernetesTestCleanup.unavailable;
        }
      }
      final outcome = await _deleteCancelledObject(
        session,
        registry,
        run,
        podPath,
        current,
      );
      if (outcome != KubernetesTestCleanup.gone) return outcome;
    }
    return job == null
        ? KubernetesTestCleanup.gone
        : await _deleteCancelledObject(session, registry, run, path, job);
  }

  Future<KubernetesTestCleanup> _deleteCancelledObject(
    KubernetesTestDeleteSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
    String path,
    Map<String, dynamic> raw,
  ) async {
    _text(_object(raw['metadata'])['resourceVersion']);
    final KubernetesTestCleanup outcome;
    try {
      outcome = await _deleteTestObject(session, registry, run, path, raw);
    } on GcmException catch (error) {
      if (error.code != GcmErrorCode.conflict) rethrow;
      return KubernetesTestCleanup.unavailable;
    }
    if (outcome != KubernetesTestCleanup.accepted) return outcome;
    final current = await KubernetesService._getIfPresent(session, path);
    if (current == null ||
        _object(current['metadata'])['uid'] !=
            _object(raw['metadata'])['uid']) {
      return KubernetesTestCleanup.gone;
    }
    return _object(current['metadata'])['deletionTimestamp'] == null
        ? outcome
        : KubernetesTestCleanup.deleting;
  }

  static bool _cancelCleanupPending(KubernetesTestRun run) =>
      run.cleanup != KubernetesTestCleanup.gone &&
      run.cleanup != KubernetesTestCleanup.protected;

  static String _cancelJobPath(KubernetesTestRun run) =>
      '${KubernetesWorkspaceTests._jobCollection(run)}/${run.jobName}';

  Future<KubernetesTestStatus> _cancelledTestWithPods(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    await _verifyTestNamespace(session, registry, run);
    final attempts = await _testPods(session, run, all: true);
    await _verifyTestNamespace(session, registry, run);
    return KubernetesTestStatus(
      run,
      KubernetesTestState.cancelled,
      pods: [
        for (final entry in attempts)
          if (!entry.pod.terminating &&
              run.podUids?[entry.pod.name] == entry.pod.uid &&
              KubernetesTestRetention._retirablePod(entry, run))
            entry.pod,
      ],
    );
  }

  static KubernetesTestStatus _cancelledStatus(KubernetesTestRun run) =>
      KubernetesTestStatus(run, KubernetesTestState.cancelled);

  static KubernetesTestStatus _cancellationUnconfirmed(
    KubernetesTestRun run, [
    String? detail,
  ]) => KubernetesTestStatus(
    run,
    KubernetesTestState.cancellationUnconfirmed,
    reason: [
      KubernetesWorkspaceTests._unconfirmedState,
      '本轮停止尚未确认。',
      ?detail,
    ].join(' '),
  );
}

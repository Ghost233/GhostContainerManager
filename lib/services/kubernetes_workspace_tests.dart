part of 'kubernetes_service.dart';

enum KubernetesTestState {
  submissionUnknown,
  submitted,
  running,
  succeeded,
  failed,
  startupFailed,
  cancellationUnconfirmed,
  cancelled,
  rejected,
  unavailable,
}

class KubernetesTestStatus {
  const KubernetesTestStatus(
    this.run,
    this.state, {
    this.pods = const [],
    this.finalPod,
    this.reason,
    this.cleanup = const [],
    this.retryPodCleanup = const {},
    this._nativeFailedPods,
    this._nativeJob,
    this._executionObserved = false,
  });

  final KubernetesTestRun run;
  final KubernetesTestState state;
  final List<KubernetesResource> pods;
  final KubernetesResource? finalPod;
  final String? reason;
  final List<({String runId, String jobName, KubernetesTestCleanup state})>
  cleanup;
  final Map<String, KubernetesTestCleanup> retryPodCleanup;
  final int? _nativeFailedPods;
  final Map<String, dynamic>? _nativeJob;
  final bool _executionObserved;

  bool get hasCleanupFeedback =>
      run.cleanup != null || retryPodCleanup.isNotEmpty || cleanup.isNotEmpty;

  Map<String, Object?> toWire() => {
    ...run.toWire(),
    if (_executionObserved) 'executed': true,
    'state': state.name,
    'pods': pods.map((pod) => pod.toWire()).toList(),
    'finalPod': ?finalPod?.toWire(),
    'reason': ?reason,
    if (hasCleanupFeedback) 'nodeResourceState': 'unverified',
    if (retryPodCleanup.isNotEmpty)
      'retryPodCleanup': retryPodCleanup.map(
        (name, state) => MapEntry(name, state.name),
      ),
    if (cleanup.isNotEmpty)
      'cleanup': [
        for (final item in cleanup)
          {
            'runId': item.runId,
            'jobName': item.jobName,
            'state': item.state.name,
          },
      ],
  };
}

extension KubernetesWorkspaceTests on KubernetesService {
  /// Reads the original Job and known pending Pod UIDs without starting retention.
  Future<List<Map<String, Object?>>> observeStartupTests(
    DirectoryRegistry registry,
    List<KubernetesTestRun> runs,
  ) async {
    try {
      return await _read(
        (session) async => [
          for (final run in runs)
            ...await _observeStartupTest(session, registry, run),
        ],
      );
    } on Object {
      return [for (final run in runs) _startupTestRow(run, 'unavailable')];
    }
  }

  Future<List<Map<String, Object?>>> _observeStartupTest(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    try {
      await _verifyTestNamespace(session, registry, run);
      final raw = await KubernetesService._getIfPresent(
        session,
        '${_jobCollection(run)}/${run.jobName}',
      );
      final job = raw == null ? null : _checkedJob(run, raw);
      final status = switch (raw) {
        null => run.jobUid == null ? 'submissionUnverified' : 'absent',
        _ when _object(raw['metadata'])['deletionTimestamp'] != null =>
          'deleting',
        _ => 'present',
      };
      final rows = [_startupTestRow(run, status, uid: job?.uid)];
      for (final entry in run.retryPodCleanup.entries) {
        if (!entry.value.needsReadback) continue;
        final name = entry.key;
        final uid = run.podUids?[name];
        var observation = 'identityUnverified';
        if (uid != null) {
          try {
            final pod = await KubernetesService._getIfPresent(
              session,
              '/api/v1/namespaces/${run.namespace}/pods/$name',
            );
            final metadata = pod == null ? null : _object(pod['metadata']);
            observation = switch (metadata) {
              null => 'absent',
              _ when metadata['uid'] != uid => 'identityChanged',
              _ when metadata['deletionTimestamp'] != null => 'deleting',
              _ => 'present',
            };
          } on Object {
            observation = 'unavailable';
          }
        }
        rows.add({
          ..._startupTestRow(run, observation),
          'kind': 'kubernetesTestPod',
          'identity': uid,
          'reference': name,
        });
      }
      return rows;
    } on Object {
      return [_startupTestRow(run, 'unavailable')];
    }
  }

  static Map<String, Object?> _startupTestRow(
    KubernetesTestRun run,
    String status, {
    String? uid,
  }) => {
    'kind': 'kubernetesTest',
    'path': run.workspace,
    'id': run.id,
    'identity': uid ?? run.jobUid,
    'reference': run.jobName,
    'status': status,
  };

  Future<KubernetesTestStatus> startWorkspaceTest({
    required String directory,
    required String file,
    bool keep = false,
    String? expectedTargetId,
    String? expectedNamespaceUid,
    Map<String, String> observedNamespaceUids = const {},
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw KubernetesService._writeUnavailable;
    final workspace = await KubernetesService._canonicalWorkspace(
      registry,
      directory,
    );
    Future<KubernetesTestStatus> start(KubernetesReadSession session) async {
      return registry.withKubernetesWorkspaceLock(workspace, () async {
        for (final previous in await registry.kubernetesTestRuns(workspace)) {
          if (previous.finished || previous.rejected) continue;
          await _reconcileTestRun(session, registry, previous);
        }
        if (session is! KubernetesWriteSession) {
          throw KubernetesService._writeUnavailable;
        }
        if (expectedTargetId != null && session.target.id != expectedTargetId) {
          throw KubernetesService._targetChanged;
        }
        final config = await KubernetesProjectConfig.load(workspace, [
          file,
        ], testJob: true);
        final name = config.namespaceFor(session.defaultNamespace);
        KubernetesService._checkNamespaceName(name);
        if (KubernetesService._systemNamespaces.contains(name)) {
          throw KubernetesService._namespaceProtected;
        }
        if (session is KubernetesTestDeleteSession) {
          await _resumeTestRetention(
            session as KubernetesTestDeleteSession,
            registry,
            workspace,
          );
        }
        return registry.withKubernetesNamespaceLock(
          session.target.id,
          name,
          () async {
            if (await KubernetesService._canonicalWorkspace(
                  registry,
                  directory,
                ) !=
                workspace) {
              throw const GcmException(GcmErrorCode.conflict, '管理目录已变更，请重选目录。');
            }
            final path = '/api/v1/namespaces/$name';
            final raw = await KubernetesService._getIfPresent(session, path);
            if (raw == null) throw _testNamespaceRequired;
            final namespace = await _workspaceNamespace(
              session,
              raw,
              name,
              workspace,
            );
            final expectedUid =
                expectedNamespaceUid ?? observedNamespaceUids[name];
            if (expectedUid != null && expectedUid != namespace.uid) {
              throw KubernetesService._namespaceChanged;
            }
            final body = config.documents.single.body;
            final metadata = _object(body['metadata']);
            final random = Random.secure();
            final id = List.generate(
              16,
              (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
            ).join();
            final run = KubernetesTestRun(
              id: id,
              workspace: workspace,
              targetId: session.target.id,
              namespace: name,
              namespaceUid: namespace.uid,
              jobName: 'gcm-test-$id',
              keep: keep,
            );
            metadata['name'] = run.jobName;
            metadata['namespace'] = name;
            _setRunLabel(metadata, id);
            final template = _object(_object(body['spec'])['template']);
            _setRunLabel(
              _object(template['metadata'] ??= <String, dynamic>{}),
              id,
            );
            await registry.registerKubernetesNamespace(
              workspace,
              session.target.id,
              namespace.uid,
              name: name,
            );
            await _assertWorkspaceNamespace(
              session,
              path,
              name,
              workspace,
              namespace.uid,
            );
            await registry.reserveKubernetesTestRun(run);
            try {
              final rawJob = await session.post(_jobCollection(run), body);
              final job = _checkedJob(run, rawJob);
              final submitted = await registry.recordKubernetesTestSubmission(
                id,
                uid: job.uid,
              );
              if (session is KubernetesTestDeleteSession) _watchTest(submitted);
              return KubernetesTestStatus(
                submitted,
                KubernetesTestState.submitted,
              );
            } on FormatException {
              if (session is KubernetesTestDeleteSession) _watchTest(run);
              return _submissionUnknown(run);
            } on FileSystemException {
              if (session is KubernetesTestDeleteSession) _watchTest(run);
              return _submissionUnknown(run);
            } on GcmException catch (error) {
              if (error.code == GcmErrorCode.invalidArgument ||
                  error.code == GcmErrorCode.permissionDenied) {
                await registry.recordKubernetesTestSubmission(
                  id,
                  rejected: true,
                  finished: true,
                );
                _notifyChanged();
                rethrow;
              }
              if (session is KubernetesTestDeleteSession) _watchTest(run);
              return _submissionUnknown(run);
            }
          },
        );
      });
    }

    return _read(
      start,
      connect: () async {
        try {
          return await open();
        } on GcmException catch (error) {
          final previous = await registry.withKubernetesWorkspaceLock(
            workspace,
            () async =>
                (await registry.kubernetesTestRuns(workspace))
                    .where((run) => !run.finished && !run.rejected)
                    .firstOrNull,
          );
          if (previous == null) rethrow;
          throw _unconfirmed(previous, cause: error);
        }
      },
    );
  }

  Future<void> _reconcileTestRun(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    final KubernetesTestStatus observed;
    try {
      observed = await _observeTestJob(session, registry, run);
    } on GcmException catch (error) {
      throw _unconfirmed(run, cause: error);
    } on FormatException catch (error) {
      throw _unconfirmed(run, cause: error);
    } on FileSystemException catch (error) {
      throw _unconfirmed(run, cause: error);
    }
    switch (observed.state) {
      case KubernetesTestState.succeeded ||
          KubernetesTestState.failed ||
          KubernetesTestState.cancelled:
        return;
      case KubernetesTestState.running:
        throw _busy(observed.run);
      default:
        throw _unconfirmed(run);
    }
  }

  Future<KubernetesTestStatus> workspaceTestStatus(
    String directory, {
    String? runId,
  }) async {
    final (registry, run) = await _findTestRun(directory, runId);
    if (run.rejected) {
      return KubernetesTestStatus(run, KubernetesTestState.rejected);
    }
    try {
      return await registry.withKubernetesWorkspaceLock(
        run.workspace,
        () async {
          final current =
              (await registry.kubernetesTestRuns(run.workspace))
                  .where((item) => item.id == run.id)
                  .firstOrNull ??
              (throw const GcmException(
                GcmErrorCode.notFound,
                'Kubernetes 测试轮次不存在。',
              ));
          if (current.cancellation == KubernetesTestCancellation.confirmed &&
              !current.keep) {
            return KubernetesTestCancellationOperations._cancelledStatus(
              current,
            );
          }
          try {
            return await _read(
              (session) => _testStatus(session, registry, current),
            );
          } on GcmException catch (error) {
            return _testStatusUnavailable(current, error.message);
          }
        },
      );
    } on GcmException catch (error) {
      return _testStatusUnavailable(run, error.message);
    } on FormatException {
      return _testStatusUnavailable(run, '无法解析原生测试状态。');
    }
  }

  Future<({KubernetesTestRun run, KubernetesResource pod, String logs})>
  workspaceTestLogs(
    String directory, {
    required String runId,
    String? podUid,
    String? container,
  }) async {
    final (registry, run) = await _findTestRun(directory, runId);
    return registry.withKubernetesWorkspaceLock(run.workspace, () async {
      final stored =
          (await registry.kubernetesTestRuns(run.workspace))
              .where((item) => item.id == run.id)
              .firstOrNull ??
          (throw const GcmException(
            GcmErrorCode.notFound,
            'Kubernetes 测试轮次不存在。',
          ));
      return _read((session) async {
        if (session is! KubernetesLogSession) throw _logsUnavailable;
        try {
          final status = await _testStatus(session, registry, stored);
          final cancelled = status.state == KubernetesTestState.cancelled;
          final job =
              status._nativeJob ??
              (podUid == null && cancelled && stored.keep
                  ? await KubernetesService._getIfPresent(
                      session,
                      '${_jobCollection(stored)}/${stored.jobName}',
                    )
                  : null);
          if (podUid == null &&
              cancelled &&
              stored.keep &&
              (job == null ||
                  _object(job['metadata'])['uid'] != stored.jobUid)) {
            throw _logsRequirePod;
          }
          if (podUid == null &&
              (job != null && !_singleCompletion(job) ||
                  status.state == KubernetesTestState.cancelled &&
                      (status.run.podUids?.length ?? 0) > 1)) {
            throw _logsRequirePod;
          }
          final pod = podUid == null
              ? status.finalPod ??
                    (status.state == KubernetesTestState.running ||
                            (status.state == KubernetesTestState.cancelled &&
                                status.run.keep)
                        ? status.pods.lastOrNull
                        : null)
              : status.pods.where((item) => item.uid == podUid).firstOrNull;
          if (pod == null) throw _logsUnavailable;
          final base =
              '/api/v1/namespaces/${run.namespace}/pods/${Uri.encodeComponent(pod.name)}';
          final query = Uri(
            queryParameters: {
              'container': ?container,
              'tailLines': '1000',
              'limitBytes': '262144',
            },
          ).query;
          final logs = await session.readLog('$base/log?$query');
          final current = KubernetesService._resource(
            KubernetesKind.pod,
            run.namespace,
            await session.get(base),
          );
          if (current.uid != pod.uid || !_ownedByRun(current, status.run)) {
            throw _logsUnavailable;
          }
          await _verifyTestNamespace(session, registry, run);
          return (run: status.run, pod: pod, logs: logs);
        } on GcmException catch (error) {
          if (identical(error, _logsUnavailable) ||
              identical(error, _logsRequirePod)) {
            rethrow;
          }
          throw GcmException(
            error.code,
            _logsUnavailable.message,
            hint: error.message,
          );
        }
      });
    });
  }

  Future<(DirectoryRegistry, KubernetesTestRun)> _findTestRun(
    String directory,
    String? runId,
  ) async {
    final registry = directoryRegistry;
    if (registry == null) throw KubernetesService._writeUnavailable;
    final workspace = await KubernetesService._canonicalWorkspace(
      registry,
      directory,
    );
    final runs = await registry.kubernetesTestRuns(workspace);
    final run = runs
        .where((run) => runId == null || run.id == runId)
        .firstOrNull;
    if (run == null) {
      throw const GcmException(
        GcmErrorCode.notFound,
        '该工作区没有匹配的 Kubernetes 测试轮次。',
      );
    }
    return (registry, run);
  }

  Future<KubernetesTestStatus> abandonTestRun(
    String directory,
    String runId, {
    bool forceStale = false,
  }) async {
    final (registry, run) = await _findTestRun(directory, runId);
    if (!run.isActive) {
      return KubernetesTestStatus(
        run,
        run.rejected
            ? KubernetesTestState.rejected
            : KubernetesTestState.cancelled,
      );
    }
    if (!forceStale) {
      await _read((session) async {
        if (session.target.id != run.targetId) {
          throw const GcmException(
            GcmErrorCode.conflict,
            '当前 Kubernetes 集群目标已变更，请确认集群已重建后使用 forceStale 放弃该测试轮次。',
          );
        }
        final ns = await KubernetesService._getIfPresent(
          session,
          '/api/v1/namespaces/${run.namespace}',
        );
        if (ns != null && _object(ns['metadata'])['uid'] == run.namespaceUid) {
          final job = await KubernetesService._getIfPresent(
            session,
            '${_jobCollection(run)}/${run.jobName}',
          );
          if (job != null &&
              (run.jobUid == null ||
                  _object(job['metadata'])['uid'] == run.jobUid)) {
            throw const GcmException(
              GcmErrorCode.conflict,
              '测试 Job 仍在集群中存在，无法直接放弃，请先取消测试。',
            );
          }
        }
      });
    }
    return registry.withKubernetesWorkspaceLock(run.workspace, () async {
      final updated = await registry.recordKubernetesTestSubmission(
        run.id,
        finished: true,
        cleanup: KubernetesTestCleanup.gone,
      );
      _testObservers.remove(run.workspace)?.cancel();
      _notifyChanged();
      return KubernetesTestStatus(updated, KubernetesTestState.cancelled);
    });
  }

  Future<bool> unregisterStaleWorkspaceNamespace(
    String directory, {
    String? targetId,
    String? namespaceUid,
    bool verifyCluster = true,
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw KubernetesService._writeUnavailable;
    final workspace = await KubernetesService._canonicalWorkspace(
      registry,
      directory,
    );
    if (verifyCluster) {
      final registrations = await registry.kubernetesNamespaceRegistrations(
        workspace,
      );
      final matching = [
        for (final entry in registrations.entries)
          if (targetId == null || entry.key == targetId)
            for (final uid in entry.value)
              if (namespaceUid == null || uid == namespaceUid)
                (targetId: entry.key, namespaceUid: uid),
      ];
      if (matching.isNotEmpty) {
        try {
          await _read((session) async {
            final liveNamespaces = await KubernetesService._list(
              session,
              '/api/v1/namespaces',
            );
            for (final entry in matching) {
              if (session.target.id != entry.targetId) continue;
              final stillPresent = liveNamespaces.any(
                (ns) => _object(ns['metadata'])['uid'] == entry.namespaceUid,
              );
              if (stillPresent) {
                throw const GcmException(
                  GcmErrorCode.conflict,
                  '该工作区命名空间仍在集群中存在，不能作为失效记录注销。',
                );
              }
            }
          });
        } on GcmException catch (error) {
          if (error.code == GcmErrorCode.conflict) rethrow;
          if (targetId == null && namespaceUid == null) rethrow;
        }
      }
    }
    // Calls DirectoryRegistry method added by w1-docker-bridge.
    final removed =
        await (registry as dynamic).unregisterStaleKubernetesNamespace(
          workspace,
          targetId: targetId,
          namespaceUid: namespaceUid,
        ) as bool;
    if (removed) _notifyChanged();
    return removed;
  }

  Future<KubernetesTestStatus> _observeTestJob(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    if (run.rejected) {
      return KubernetesTestStatus(run, KubernetesTestState.rejected);
    }
    if (run.cancellation == KubernetesTestCancellation.confirmed) {
      return KubernetesTestCancellationOperations._cancelledStatus(run);
    }
    await _verifyTestNamespace(session, registry, run);
    final raw = await KubernetesService._getIfPresent(
      session,
      '${_jobCollection(run)}/${run.jobName}',
    );
    if (raw == null) {
      if (run.startupFailure != null) return _startupFailedStatus(run);
      if (run.cancellation != null && !run.finished) {
        return KubernetesTestCancellationOperations._cancellationUnconfirmed(
          run,
        );
      }
      return run.jobUid == null
          ? _submissionUnknown(run)
          : KubernetesTestStatus(
              run,
              KubernetesTestState.unavailable,
              reason: run.cleanup == KubernetesTestCleanup.gone
                  ? '原 Job 已不存在。'
                  : '$_unconfirmedState 当前读不到原生 Job。',
            );
    }
    final job = _checkedJob(run, raw);
    final native = _object(raw['status'] ?? <String, dynamic>{});
    final stopped =
        (native['active'] ?? 0) == 0 && (native['terminating'] ?? 0) == 0;
    final completed =
        stopped && KubernetesService._condition(native, 'Complete') == true;
    final failed =
        stopped && KubernetesService._condition(native, 'Failed') == true;
    await _verifyTestNamespace(session, registry, run);
    final recorded = await registry.recordKubernetesTestSubmission(
      run.id,
      uid: job.uid,
      finished: completed || failed,
    );
    if (recorded.cancellation == KubernetesTestCancellation.confirmed) {
      return KubernetesTestCancellationOperations._cancelledStatus(recorded);
    }
    if (recorded.cancellation == KubernetesTestCancellation.requested &&
        !recorded.finished) {
      final terminal =
          KubernetesService._condition(native, 'Complete') == true ||
          KubernetesService._condition(native, 'Failed') == true;
      final spec = _object(raw['spec']);
      if (terminal || spec['suspend'] == true || (native['active'] ?? 0) == 0) {
        return _observeCancellation(
          session,
          registry,
          recorded,
          raw,
          job,
          native,
          stopped && !terminal,
        );
      }
    }
    return KubernetesTestStatus(
      recorded,
      completed
          ? KubernetesTestState.succeeded
          : failed
          ? KubernetesTestState.failed
          : KubernetesTestState.running,
      nativeFailedPods: native['failed'] is int
          ? native['failed'] as int
          : null,
      nativeJob: raw,
    );
  }

  Future<KubernetesTestStatus> _testStatus(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    final observed = await _observeTestJob(session, registry, run);
    if (observed.state == KubernetesTestState.cancelled && observed.run.keep) {
      return _cancelledTestWithPods(session, registry, observed.run);
    }
    if (observed.state != KubernetesTestState.running &&
        observed.state != KubernetesTestState.succeeded &&
        observed.state != KubernetesTestState.failed) {
      return observed;
    }
    final job = observed._nativeJob!;
    final singleCompletion = _singleCompletion(job);
    final attempts = await _testPods(
      session,
      observed.run,
      all: !singleCompletion || observed.state == KubernetesTestState.failed,
    );
    final pods = attempts.map((entry) => entry.pod).toList();
    await _verifyTestNamespace(session, registry, run);
    if (observed.run.startupFailure != null) {
      return _startupFailedStatus(observed.run, pods: pods);
    }
    if (observed.state == KubernetesTestState.failed) {
      final reason = KubernetesTestRetention._startupFailure(
        observed.run,
        job,
        attempts,
      );
      if (reason != null) {
        return KubernetesTestStatus(
          observed.run,
          KubernetesTestState.startupFailed,
          pods: pods,
          reason: reason,
          nativeJob: job,
        );
      }
      if (!observed.run.executed &&
          !attempts.any(
            (attempt) =>
                KubernetesTestRetention._testProgramExecuted(attempt.raw),
          )) {
        return KubernetesTestStatus(
          observed.run,
          KubernetesTestState.unavailable,
          pods: pods,
          reason: '$_unconfirmedState Job 已结束，测试程序的启动情况仍待核实。',
          nativeJob: job,
        );
      }
    }
    final result = singleCompletion
        ? _finalAttempt(
            observed.state,
            attempts,
            observed.run.finalPodUid,
            observed._nativeFailedPods,
          )
        : null;
    bool confirmsExecution(_TestAttempt attempt) =>
        !attempt.pod.terminating &&
        KubernetesTestRetention._retirablePod(attempt, observed.run) &&
        KubernetesTestRetention._testProgramExecuted(attempt.raw);
    final executed = singleCompletion
        ? result != null && confirmsExecution(result)
        : observed.state != KubernetesTestState.running &&
              attempts.any(confirmsExecution);
    final recorded = executed
        ? await registry.recordKubernetesTestSubmission(
            run.id,
            // Legacy readers use persisted executed to authorize orphan deletion.
            executed: singleCompletion,
            finalPodUid: observed.state == KubernetesTestState.succeeded
                ? result?.pod.uid
                : null,
            podUids:
                singleCompletion ||
                    KubernetesTestRetention._completeMultiCompletionResult(
                      observed.run,
                      job,
                      attempts,
                    )
                ? KubernetesTestRetention._podIdentities(attempts)
                : null,
          )
        : observed.run;
    final older = (await registry.kubernetesTestRuns(run.workspace))
        .skipWhile((record) => record.id != run.id)
        .skip(1);
    return KubernetesTestStatus(
      recorded,
      observed.state,
      pods: pods,
      finalPod: result?.pod,
      reason: !singleCompletion && observed.state != KubernetesTestState.running
          ? '多完成 Job 有多个结果 Pod，请按 Pod 查看日志。'
          : null,
      nativeJob: job,
      executionObserved: executed,
      retryPodCleanup: recorded.retryPodCleanup,
      cleanup: [
        for (final record in older)
          if (record.cleanup case final state?)
            (runId: record.id, jobName: record.jobName, state: state),
      ],
    );
  }

  Future<List<_TestAttempt>> _testPods(
    KubernetesReadSession session,
    KubernetesTestRun run, {
    bool all = false,
    bool includeRecordedOrphans = false,
  }) async {
    final related = await KubernetesService._list(
      session,
      '/api/v1/namespaces/${run.namespace}/pods',
      labelSelector: all ? null : '${KubernetesTestRun.label}=${run.id}',
    );
    return <_TestAttempt>[
          for (final entry in related)
            (
              raw: entry,
              pod: KubernetesService._resource(
                KubernetesKind.pod,
                run.namespace,
                entry,
              ),
              created:
                  _optionalText(
                    _object(entry['metadata'])['creationTimestamp'],
                  ) ??
                  '',
            ),
        ]
        .where(
          (entry) =>
              _ownedByRun(entry.pod, run) ||
              (includeRecordedOrphans &&
                  run.podUids?[entry.pod.name] == entry.pod.uid),
        )
        .toList()
      ..sort((a, b) {
        final timestamp = a.created.compareTo(b.created);
        return timestamp == 0 ? a.pod.name.compareTo(b.pod.name) : timestamp;
      });
  }

  static KubernetesTestStatus _startupFailedStatus(
    KubernetesTestRun run, {
    List<KubernetesResource> pods = const [],
    String? reason,
  }) => KubernetesTestStatus(
    run,
    KubernetesTestState.startupFailed,
    pods: pods,
    reason: [run.startupFailure!, ?reason].join('\n'),
  );

  static KubernetesTestStatus _testStatusUnavailable(
    KubernetesTestRun run,
    String reason,
  ) => run.cancellation == KubernetesTestCancellation.confirmed
      ? KubernetesTestCancellationOperations._cancelledStatus(run)
      : run.cancellation != null && !run.finished
      ? KubernetesTestCancellationOperations._cancellationUnconfirmed(
          run,
          reason,
        )
      : run.startupFailure != null
      ? _startupFailedStatus(run, reason: reason)
      : KubernetesTestStatus(
          run,
          KubernetesTestState.unavailable,
          reason: '$_unconfirmedState $reason',
        );

  static _TestAttempt? _finalAttempt(
    KubernetesTestState state,
    List<_TestAttempt> attempts, [
    String? finalPodUid,
    int? nativeFailedPods,
  ]) {
    final phase = switch (state) {
      KubernetesTestState.succeeded => 'Succeeded',
      KubernetesTestState.failed => 'Failed',
      _ => null,
    };
    if (phase == null) return null;
    final matching = attempts.where((entry) => entry.pod.phase == phase);
    if (finalPodUid != null) {
      return matching
          .where((entry) => entry.pod.uid == finalPodUid)
          .singleOrNull;
    }
    if (phase == 'Failed' &&
        nativeFailedPods != null &&
        matching.length != nativeFailedPods) {
      return null;
    }
    if (state == KubernetesTestState.succeeded) return matching.singleOrNull;
    // Count every failed Pod above. Only a proven startup failure can be
    // excluded when choosing the final test attempt.
    final candidates = matching.where(
      (entry) =>
          entry.pod.terminating ||
          KubernetesTestRetention._neverStartedReason(entry.raw) == null,
    );
    if (candidates.length <= 1) return candidates.singleOrNull;
    final latest = candidates.reduce((a, b) => _createdBefore(a, b) ? b : a);
    return candidates.every(
          (entry) =>
              entry.pod.uid == latest.pod.uid || _createdBefore(entry, latest),
        )
        ? latest
        : null;
  }

  static bool _singleCompletion(Map<String, dynamic> job) {
    final spec = _object(job['spec']);
    return (spec['parallelism'] ?? 1) == 1 &&
        (spec['completions'] ?? 1) == 1 &&
        (spec['completionMode'] ?? 'NonIndexed') == 'NonIndexed';
  }

  static bool _createdBefore(_TestAttempt earlier, _TestAttempt later) {
    final first = DateTime.tryParse(earlier.created);
    final second = DateTime.tryParse(later.created);
    return first != null && second != null && first.isBefore(second);
  }

  Future<void> _verifyTestNamespace(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    if (run.targetId != session.target.id) {
      throw KubernetesService._targetChanged;
    }
    if (await registry.kubernetesNamespaceOwner(
          run.targetId,
          run.namespaceUid,
        ) !=
        run.workspace) {
      throw _testNamespaceRequired;
    }
    await _assertWorkspaceNamespace(
      session,
      '/api/v1/namespaces/${run.namespace}',
      run.namespace,
      run.workspace,
      run.namespaceUid,
    );
  }

  static KubernetesResource _checkedJob(
    KubernetesTestRun run,
    Map<String, dynamic> raw,
  ) {
    final job = KubernetesService._resource(
      KubernetesKind.job,
      run.namespace,
      raw,
    );
    final labels = _object(
      _object(raw['metadata'])['labels'] ?? <String, dynamic>{},
    );
    if (job.name != run.jobName ||
        labels[KubernetesTestRun.label] != run.id ||
        (run.jobUid != null && run.jobUid != job.uid)) {
      throw const GcmException(
        GcmErrorCode.conflict,
        'Kubernetes 测试 Job 身份与登记不符。',
      );
    }
    return job;
  }

  static bool _ownedByRun(KubernetesResource pod, KubernetesTestRun run) =>
      pod.owners.any((owner) => _isRunController(owner, run));

  static bool _isRunController(
    KubernetesOwnerReference owner,
    KubernetesTestRun run,
  ) =>
      owner.controller &&
      owner.apiVersion == 'batch/v1' &&
      owner.kind == 'Job' &&
      owner.name == run.jobName &&
      owner.uid == run.jobUid;

  static void _setRunLabel(Map<String, dynamic> metadata, String id) {
    final labels = _object(metadata['labels'] ??= <String, dynamic>{});
    labels[KubernetesTestRun.label] = id;
  }

  static String _jobCollection(KubernetesTestRun run) =>
      '/apis/batch/v1/namespaces/${run.namespace}/jobs';

  static KubernetesTestStatus _submissionUnknown(KubernetesTestRun run) =>
      KubernetesTestStatus(
        run,
        KubernetesTestState.submissionUnknown,
        reason: '$_unconfirmedState Job 提交结果仍待核实。',
      );

  static const _unconfirmedState = '状态暂无法确认，已保留测试轮次和结果。';

  static GcmException _unconfirmed(KubernetesTestRun run, {Object? cause}) =>
      GcmException(
        GcmErrorCode.conflict,
        _unconfirmedState,
        hint: _runHint(run),
        cause: cause,
      );

  static GcmException _busy(KubernetesTestRun run) => GcmException(
    GcmErrorCode.conflict,
    '工作区忙，已有 Kubernetes 测试正在运行。',
    hint: _runHint(run),
  );

  static String _runHint(KubernetesTestRun run) =>
      '轮次 ${run.id} · Job ${run.namespace}/${run.jobName}';

  static const _testNamespaceRequired = GcmException(
    GcmErrorCode.conflict,
    '测试 Job 须使用可归属当前工作区的既有命名空间。请检查清单或当前 context 的有效命名空间。',
  );
  static const _logsUnavailable = GcmException(
    GcmErrorCode.notFound,
    '原生测试 Pod 日志当前不可用。',
  );
  static const _logsRequirePod = GcmException(
    GcmErrorCode.notFound,
    '无法为该测试轮次选择默认 Pod，请指定 podUid。',
  );
}

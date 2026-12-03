part of 'kubernetes_service.dart';

enum KubernetesTestState {
  submissionUnknown,
  submitted,
  running,
  succeeded,
  failed,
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
  });

  final KubernetesTestRun run;
  final KubernetesTestState state;
  final List<KubernetesResource> pods;
  final KubernetesResource? finalPod;
  final String? reason;

  Map<String, Object?> toWire() => {
    ...run.toWire(),
    'state': state.name,
    'pods': pods.map((pod) => pod.toWire()).toList(),
    'finalPod': ?finalPod?.toWire(),
    'reason': ?reason,
  };
}

extension KubernetesWorkspaceTests on KubernetesService {
  Future<KubernetesTestStatus> startWorkspaceTest({
    required String directory,
    required String file,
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
    return _read((session) async {
      if (session is! KubernetesWriteSession) {
        throw KubernetesService._writeUnavailable;
      }
      if (expectedTargetId != null && session.target.id != expectedTargetId) {
        throw KubernetesService._targetChanged;
      }
      return registry.withKubernetesWorkspaceLock(workspace, () async {
        for (final previous in await registry.kubernetesTestRuns(workspace)) {
          if (previous.finished || previous.rejected) continue;
          // Require an explicit status or log request to reconcile an uncertain
          // submission. A repeated start must never be that acknowledgement.
          if (previous.jobUid == null ||
              previous.targetId != session.target.id) {
            throw _busy(previous);
          }
          final KubernetesTestStatus status;
          try {
            status = await _testStatus(session, registry, previous);
          } on GcmException {
            throw _busy(previous);
          } on FormatException {
            throw _busy(previous);
          }
          if (!status.run.finished) throw _busy(previous);
        }
        final config = await KubernetesProjectConfig.load(workspace, [
          file,
        ], testJob: true);
        final name = config.namespaceFor(session.defaultNamespace);
        KubernetesService._checkNamespaceName(name);
        if (KubernetesService._systemNamespaces.contains(name)) {
          throw KubernetesService._namespaceProtected;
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
            final registeredOwner = await registry.kubernetesNamespaceOwner(
              session.target.id,
              namespace.uid,
            );
            if (registeredOwner == null &&
                metadata['namespace'] == null &&
                expectedNamespaceUid == null) {
              throw _testNamespaceRequired;
            }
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
              return KubernetesTestStatus(
                submitted,
                KubernetesTestState.submitted,
              );
            } on FormatException {
              return _submissionUnknown(run);
            } on FileSystemException {
              return _submissionUnknown(run);
            } on GcmException catch (error) {
              if (error.code == GcmErrorCode.invalidArgument ||
                  error.code == GcmErrorCode.permissionDenied) {
                await registry.recordKubernetesTestSubmission(
                  id,
                  rejected: true,
                );
                rethrow;
              }
              return _submissionUnknown(run);
            }
          },
        );
      });
    });
  }

  Future<KubernetesTestStatus> workspaceTestStatus(
    String directory, {
    String? runId,
  }) async {
    final (registry, run) = await _findTestRun(directory, runId);
    if (run.rejected) {
      return KubernetesTestStatus(run, KubernetesTestState.rejected);
    }
    return _read((session) => _testStatus(session, registry, run));
  }

  Future<({KubernetesTestRun run, KubernetesResource pod, String logs})>
  workspaceTestLogs(
    String directory, {
    required String runId,
    String? podUid,
    String? container,
  }) async {
    final (registry, run) = await _findTestRun(directory, runId);
    return _read((session) async {
      if (session is! KubernetesLogSession) throw _logsUnavailable;
      try {
        final status = await _testStatus(session, registry, run);
        final pod = podUid == null
            ? status.finalPod ?? status.pods.lastOrNull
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
        if (identical(error, _logsUnavailable)) rethrow;
        throw GcmException(
          error.code,
          _logsUnavailable.message,
          hint: error.message,
        );
      }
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

  Future<KubernetesTestStatus> _testStatus(
    KubernetesReadSession session,
    DirectoryRegistry registry,
    KubernetesTestRun run,
  ) async {
    if (run.rejected) {
      return KubernetesTestStatus(run, KubernetesTestState.rejected);
    }
    await _verifyTestNamespace(session, registry, run);
    final raw = await KubernetesService._getIfPresent(
      session,
      '${_jobCollection(run)}/${run.jobName}',
    );
    if (raw == null) {
      return run.jobUid == null
          ? _submissionUnknown(run)
          : KubernetesTestStatus(
              run,
              KubernetesTestState.unavailable,
              reason: '原生 Job 已不可用。',
            );
    }
    final job = _checkedJob(run, raw);
    final native = _object(raw['status'] ?? <String, dynamic>{});
    final completed = KubernetesService._condition(native, 'Complete') == true;
    final failed = KubernetesService._condition(native, 'Failed') == true;
    final related = await KubernetesService._list(
      session,
      '/api/v1/namespaces/${run.namespace}/pods',
      labelSelector: '${KubernetesTestRun.label}=${run.id}',
    );
    final observed = run.recordSubmission(
      uid: job.uid,
      finished: completed || failed,
    );
    final attempts =
        [
          for (final entry in related)
            (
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
        ].where((entry) => _ownedByRun(entry.pod, observed)).toList()..sort((
          a,
          b,
        ) {
          final timestamp = a.created.compareTo(b.created);
          return timestamp == 0 ? a.pod.name.compareTo(b.pod.name) : timestamp;
        });
    final pods = attempts.map((entry) => entry.pod).toList();
    await _verifyTestNamespace(session, registry, run);
    final recorded = await registry.recordKubernetesTestSubmission(
      run.id,
      uid: job.uid,
      finished: completed || failed,
    );
    return KubernetesTestStatus(
      recorded,
      completed
          ? KubernetesTestState.succeeded
          : failed
          ? KubernetesTestState.failed
          : KubernetesTestState.running,
      pods: pods,
      finalPod: completed || failed
          ? pods
                .where(
                  (pod) => pod.phase == (completed ? 'Succeeded' : 'Failed'),
                )
                .lastOrNull
          : null,
    );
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
      pod.owners.any(
        (owner) =>
            owner.controller &&
            owner.apiVersion == 'batch/v1' &&
            owner.kind == 'Job' &&
            owner.name == run.jobName &&
            owner.uid == run.jobUid,
      );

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
        reason: 'Job 提交结果尚未确认，已保留本轮。请使用轮次 ID 查看状态。',
      );

  static GcmException _busy(KubernetesTestRun run) => GcmException(
    GcmErrorCode.conflict,
    '工作区忙，已有 Kubernetes 测试轮次待确认或正在运行。',
    hint: '轮次 ${run.id} · Job ${run.namespace}/${run.jobName}',
  );

  static const _testNamespaceRequired = GcmException(
    GcmErrorCode.conflict,
    '测试 Job 须使用归属当前工作区的既有命名空间。首次运行请在 Job 清单中明确指定命名空间。',
  );
  static const _logsUnavailable = GcmException(
    GcmErrorCode.notFound,
    '原生测试 Pod 日志当前不可用。',
  );
}

part of 'kubernetes_service.dart';

typedef KubernetesWorkspaceReleaseReport = ({
  List<Map<String, Object?>> candidates,
  List<Map<String, Object?>> retained,
  List<Map<String, Object?>> unavailable,
  List<Map<String, Object?>> unassociated,
});

extension KubernetesWorkspaceRelease on KubernetesService {
  Future<KubernetesWorkspaceReleaseReport> assessKubernetesWorkspaceRelease(
    String directory, {
    WorkspacePowerAction? workspaceAction,
    bool preauthorized = false,
  }) async {
    try {
      return await _read(
        (session) => _inspectRelease(
          session,
          directory,
          workspaceAction: workspaceAction,
          preauthorized: preauthorized,
        ),
      );
    } on Object catch (error) {
      return (
        candidates: <Map<String, Object?>>[],
        retained: <Map<String, Object?>>[],
        unavailable: <Map<String, Object?>>[
          {
            'engine': 'kubernetes',
            'reference': 'Kubernetes 工作区',
            'reason': error is GcmException
                ? error.code.name
                : 'inventoryIncomplete',
            'action': 'retain',
          },
        ],
        unassociated: <Map<String, Object?>>[],
      );
    }
  }

  Future<KubernetesWorkspaceReleaseReport> _inspectRelease(
    KubernetesReadSession session,
    String directory, {
    bool executing = false,
    WorkspacePowerAction? workspaceAction,
    bool preauthorized = false,
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw KubernetesService._registryUnavailable;
    final canonicalDirectory = await KubernetesService._canonicalWorkspace(
      registry,
      directory,
    );
    final retained = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[];
    final unassociated = <Map<String, Object?>>[];
    final inspection = _KubernetesReleaseInspection(
      canonicalDirectory,
      registry,
      await registry.kubernetesServiceOwnerships(canonicalDirectory),
      executing: executing,
      workspaceAction: workspaceAction,
      preauthorized: preauthorized,
    );
    final preview = _KubernetesCleanupPreview(
      registry,
      retained,
      unavailable,
      unassociated,
      release: inspection,
    )..targetId = session.target.id;
    await preview.observe(
      session,
      canonicalDirectory,
      await registry.kubernetesNamespaceRegistrations(canonicalDirectory),
      CleanupPreviewMode.workspace,
      await registry.directoryIdentity(canonicalDirectory),
      false,
    );
    for (final row in inspection.rows) {
      bool sameObject(Map<String, Object?> other) =>
          row['targetId'] == other['targetId'] &&
          row['namespaceUid'] == other['namespaceUid'] &&
          row['kind'] == other['kind'] &&
          row['identity'] == other['identity'];
      retained.removeWhere(sameObject);
      unassociated.removeWhere(sameObject);
    }
    final candidates = <Map<String, Object?>>[];
    final possible = {
      for (final row in inspection.rows)
        if (row['reason'] == 'eligible') row['id'],
    };
    if (unavailable.isNotEmpty) {
      possible.clear();
    } else {
      var changed = true;
      while (changed) {
        changed = false;
        for (final row in inspection.rows) {
          final id = row['id'];
          if (!possible.contains(id)) continue;
          final dependsOn = (row['dependsOn'] as List).cast<String>();
          final requiredTargets = inspection.coRetainTargets[id];
          if (!dependsOn.every(possible.contains) ||
              (requiredTargets != null &&
                  !requiredTargets.every(possible.contains))) {
            possible.remove(id);
            changed = true;
          }
        }
      }
    }
    for (final row in inspection.rows) {
      if (row['reason'] == 'eligible') {
        if (possible.contains(row['id'])) {
          candidates.add(row);
          continue;
        }
        final reason = unavailable.isEmpty
            ? 'dependentKubernetesObject'
            : 'inventoryIncomplete';
        row.addAll({
          'action': 'retain',
          'reason': reason,
          'reasons': [reason],
        });
      }
      retained.add(row);
    }
    return (
      candidates: candidates,
      retained: retained,
      unavailable: unavailable,
      unassociated: unassociated,
    );
  }

  Future<RetainedCleanupOutcome> executeKubernetesWorkspaceRelease(
    String directory,
    Map<String, Object?> candidate,
    Future<void> Function() beforeMutation, {
    bool Function()? approvalCurrent,
    bool preauthorized = false,
  }) async {
    RetainedCleanupOutcome skip(String reason) =>
        (status: RetainedCleanupStatus.skipped, reason: reason);
    RetainedCleanupOutcome fail(String reason) =>
        (status: RetainedCleanupStatus.failed, reason: reason);
    var drainStarted = false;
    var deleteSubmitted = false;
    try {
      return await _read((session) async {
        if (session.target.id != candidate['targetId']) {
          return skip('targetChanged');
        }
        if (session is! KubernetesReleaseDeleteSession) {
          return skip('capabilityUnavailable');
        }
        final observed = await _observeRelease(session, candidate);
        if (observed['observation'] == 'absent') {
          return (
            status: RetainedCleanupStatus.alreadyAbsent,
            reason: 'absenceVerified',
          );
        }
        final root = (observed['remainingObjects'] as List)
            .whereType<Map>()
            .firstWhere(
              (row) => row['identity'] == candidate['identity'],
              orElse: () => const {},
            );
        if (root.isEmpty || root['terminating'] == true) {
          return skip('releaseInProgress');
        }
        Future<Map<String, Object?>?> validate() async {
          final current = await _inspectRelease(
            session,
            directory,
            executing: true,
            preauthorized: preauthorized,
          );
          final matches = current.candidates.where(
            (row) => row['id'] == candidate['id'],
          );
          final fresh = matches.singleOrNull;
          if (fresh == null ||
              const [
                'targetId',
                'namespace',
                'namespaceUid',
                'kind',
                'reference',
                'identity',
                'resourceVersion',
                'drainUrl',
                'children',
                'workspaceVolumes',
              ].any(
                (key) => jsonEncode(fresh[key]) != jsonEncode(candidate[key]),
              ) ||
              (preauthorized &&
                  fresh['sourceDigest'] != candidate['sourceDigest']) ||
              (fresh['dependsOn'] as List).isNotEmpty) {
            return null;
          }
          return fresh;
        }

        if (await validate() == null) return skip('protectionChanged');
        final drainUrl = candidate['drainUrl'] as String?;
        final route = drainUrl == null ? null : workspaceDrainUri(drainUrl);
        if (preauthorized && route == null) return skip('protectionChanged');
        await beforeMutation();
        if (approvalCurrent?.call() == false) return skip('planExpired');
        if (route != null) {
          final proof = _releaseDrainIdentity(candidate);
          if (!await readWorkspaceDrain(
            route,
            proof,
            initiate: !preauthorized,
            requireTaskEnd: preauthorized,
            beforePost: approvalCurrent,
            onPost: () => drainStarted = true,
          )) {
            if (drainStarted) return fail('drainResultUnverified');
            return skip(
              approvalCurrent?.call() == false
                  ? 'planExpired'
                  : 'drainUnverified',
            );
          }
          if (await validate() == null ||
              !await readWorkspaceDrain(
                route,
                proof,
                requireDrained: true,
                requireTaskEnd: preauthorized,
              )) {
            return drainStarted
                ? fail('drainedProtectionChanged')
                : skip('protectionChanged');
          }
        } else if (await validate() == null) {
          return skip('protectionChanged');
        }
        if (approvalCurrent?.call() == false) {
          return drainStarted
              ? fail('drainedPlanExpired')
              : skip('planExpired');
        }
        deleteSubmitted = true;
        await session.deleteReleaseObject(
          _releaseObjectPath(
            _text(candidate['namespace']),
            _text(candidate['kind']),
            _text(candidate['reference']),
          ),
          _text(candidate['identity']),
          _text(candidate['resourceVersion']),
        );
        for (var attempt = 0; attempt < 5; attempt++) {
          final state = await _observeRelease(session, candidate);
          if (state['observation'] == 'absent') {
            return (
              status: RetainedCleanupStatus.deleted,
              reason: 'absenceVerified',
            );
          }
          if ((state['finalizers'] as List).isNotEmpty &&
              state['progress'] == 'deleting') {
            return (
              status: RetainedCleanupStatus.pending,
              reason: 'finalizersPending',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        return (status: RetainedCleanupStatus.pending, reason: 'stillPresent');
      });
    } on GcmException catch (error) {
      return switch (error.code) {
        GcmErrorCode.conflict ||
        GcmErrorCode.notFound ||
        GcmErrorCode.invalidArgument =>
          drainStarted || deleteSubmitted
              ? fail('drainedIdentityChanged')
              : skip('identityChanged'),
        GcmErrorCode.permissionDenied => (
          status: RetainedCleanupStatus.failed,
          reason: 'permissionDenied',
        ),
        _ => (
          status: deleteSubmitted
              ? RetainedCleanupStatus.pending
              : drainStarted
              ? RetainedCleanupStatus.failed
              : RetainedCleanupStatus.skipped,
          reason: drainStarted && !deleteSubmitted
              ? 'drainedReadbackUnavailable'
              : 'readbackUnavailable',
        ),
      };
    }
  }

  Future<Map<String, Object?>> observeKubernetesWorkspaceRelease(
    Map<String, Object?> target,
  ) async {
    try {
      return await _read((session) => _observeRelease(session, target));
    } on Object {
      return {
        'observation': 'unavailable',
        'progress': 'unavailable',
        'remainingObjects': const [],
        'finalizers': const [],
      };
    }
  }
}

Future<Map<String, Object?>> _observeRelease(
  KubernetesReadSession session,
  Map<String, Object?> target,
) async {
  final namespace = _text(target['namespace']);
  final namespaceUid = _text(target['namespaceUid']);
  KubernetesService._checkNamespaceName(namespace);
  if (session.target.id != target['targetId']) throw const FormatException();
  Future<void> verifyNamespace() async {
    final ns = await session.get('/api/v1/namespaces/$namespace');
    final metadata = _object(ns['metadata']);
    if (metadata['uid'] != namespaceUid || metadata['name'] != namespace) {
      throw const FormatException();
    }
  }

  await verifyNamespace();
  final entries = [target, ..._array(target['children']).map(_object)];
  final present = <Map<String, Object?>>[];
  for (final entry in entries) {
    final kind = _text(entry['kind']);
    final name = _text(entry['reference']);
    final uid = _text(entry['identity']);
    final raw = await KubernetesService._getIfPresent(
      session,
      _releaseObjectPath(namespace, kind, name),
    );
    if (raw == null) continue;
    final metadata = _object(raw['metadata']);
    if (metadata['uid'] != uid ||
        metadata['name'] != name ||
        metadata['namespace'] != namespace) {
      throw const FormatException();
    }
    present.add({
      'kind': kind,
      'reference': name,
      'identity': uid,
      'terminating': metadata['deletionTimestamp'] != null,
      'finalizers': _array(metadata['finalizers'] ?? const [])
          .map(_text)
          .toList(),
    });
  }
  await verifyNamespace();
  return {
    'observation': present.isEmpty ? 'absent' : 'present',
    'progress': present.isEmpty
        ? 'alreadyAbsent'
        : present.any((item) => item['terminating'] == true)
        ? 'deleting'
        : 'submissionUnverified',
    'remainingObjects': present,
    'finalizers': [
      for (final item in present) ...item['finalizers'] as List<String>,
    ],
  };
}

String _releaseObjectPath(String namespace, String kind, String name) {
  final collection = switch (kind) {
    'Deployment' => ('/apis/apps/v1', 'deployments'),
    'ReplicaSet' => ('/apis/apps/v1', 'replicasets'),
    'StatefulSet' => ('/apis/apps/v1', 'statefulsets'),
    'DaemonSet' => ('/apis/apps/v1', 'daemonsets'),
    'ControllerRevision' => ('/apis/apps/v1', 'controllerrevisions'),
    'CronJob' => ('/apis/batch/v1', 'cronjobs'),
    'Job' => ('/apis/batch/v1', 'jobs'),
    'Pod' => ('/api/v1', 'pods'),
    'Service' => ('/api/v1', 'services'),
    'ConfigMap' => ('/api/v1', 'configmaps'),
    'Secret' => ('/api/v1', 'secrets'),
    'PersistentVolumeClaim' => ('/api/v1', 'persistentvolumeclaims'),
    'Ingress' => ('/apis/networking.k8s.io/v1', 'ingresses'),
    'HorizontalPodAutoscaler' => (
      '/apis/autoscaling/v2',
      'horizontalpodautoscalers',
    ),
    'EndpointSlice' => ('/apis/discovery.k8s.io/v1', 'endpointslices'),
    'Endpoints' => ('/api/v1', 'endpoints'),
    _ => throw const FormatException(),
  };
  return '${collection.$1}/namespaces/$namespace/${collection.$2}/${Uri.encodeComponent(name)}';
}

Map<String, String> _releaseDrainIdentity(Map<String, Object?> row) => {
  'kubernetesUid': _text(row['identity']),
  'targetId': _text(row['targetId']),
  'namespaceUid': _text(row['namespaceUid']),
  'kind': _text(row['kind']),
};

class _KubernetesReleaseInspection {
  _KubernetesReleaseInspection(
    this.directory,
    this.registry,
    this.ownerships, {
    required this.executing,
    this.workspaceAction,
    required this.preauthorized,
  });

  final String directory;
  final DirectoryRegistry registry;
  final List<KubernetesServiceOwnership> ownerships;
  final bool executing;
  final WorkspacePowerAction? workspaceAction;
  final bool preauthorized;
  final rows = <Map<String, Object?>>[];
  final coRetainTargets = <String, Set<String>>{};

  Future<void> considerNamespace(
    KubernetesReadSession session,
    _CleanupKubeObject namespace,
    List<_CleanupKubeObject> objects,
    List<KubernetesTestRun> runs,
    List<JointTestGroup> groups,
    String? directoryProtection, {
    required void Function(String kind, String reason) reportFailure,
  }) async {
    final target = session.target.id;
    final registrations = {
      for (final record in ownerships)
        if (record.targetId == target &&
            record.namespaceUid == namespace.uid &&
            KubernetesServiceOwnership.supportedKinds.contains(record.kind))
          (record.kind, record.name, record.uid): record,
    };
    if (registrations.isEmpty) return;
    final combined = List<_CleanupKubeObject>.from(objects);
    final seenUids = {for (final item in combined) item.uid};
    var extraReadFailed = false;
    void addObserved(_CleanupKubeObject item) {
      if (item.metadata['namespace'] != namespace.name) {
        throw const FormatException();
      }
      if (seenUids.add(item.uid)) combined.add(item);
    }

    // Fetch registered ConfigMaps and Secrets individually so release never
    // enumerates unrelated Secrets or pulls system ConfigMaps like kube-root-ca.crt.
    final seenSingle = <(String, String)>{};
    for (final record in registrations.values) {
      if (record.kind != 'ConfigMap' && record.kind != 'Secret') continue;
      if (!seenSingle.add((record.kind, record.name))) continue;
      try {
        final raw = await KubernetesService._getIfPresent(
          session,
          _releaseObjectPath(namespace.name, record.kind, record.name),
        );
        if (raw != null) addObserved(_CleanupKubeObject(record.kind, raw));
      } on Object {
        extraReadFailed = true;
        reportFailure(record.kind, 'inventoryIncomplete');
      }
    }
    final hasRegisteredHpa = registrations.values.any(
      (record) => record.kind == 'HorizontalPodAutoscaler',
    );
    final hasScalableRegistration = registrations.values.any(
      (record) => record.kind == 'Deployment' || record.kind == 'StatefulSet',
    );
    if (hasRegisteredHpa || hasScalableRegistration) {
      try {
        for (final raw in await KubernetesService._list(
          session,
          '/apis/autoscaling/v2/namespaces/${namespace.name}/horizontalpodautoscalers',
        )) {
          addObserved(_CleanupKubeObject('HorizontalPodAutoscaler', raw));
        }
      } on GcmException catch (error) {
        if (hasRegisteredHpa || error.code != GcmErrorCode.notFound) {
          extraReadFailed = true;
          reportFailure('HorizontalPodAutoscaler', 'inventoryIncomplete');
        }
      } on Object {
        extraReadFailed = true;
        reportFailure('HorizontalPodAutoscaler', 'inventoryIncomplete');
      }
    }
    objects = combined;
    final registered = objects
        .where(
          (item) => registrations.containsKey((item.kind, item.name, item.uid)),
        )
        .toList();
    if (registered.isEmpty) return;
    final policy = await registry.cleanupPolicy(directory);
    final pending = {
      for (final record in await registry.retainedCleanupRecords(directory))
        if (record.outcome.status.needsReadback) record.id,
    };
    final operationPending =
        (await registry.pendingIntents()).any(
          (intent) => intent.directory == directory,
        ) ||
        (!executing &&
            await registry.kubernetesNamespaceBusy(target, namespace.name));
    final namespaceInUse =
        runs.any(
          (run) =>
              run.targetId == target &&
              run.namespaceUid == namespace.uid &&
              run.isActive,
        ) ||
        groups.any(
          (group) => group.members.any(
            (member) => member.namespaceUid == namespace.uid,
          ),
        );
    final protections = [
      ?directoryProtection,
      if (workspaceAction == null
          ? session is! KubernetesReleaseDeleteSession
          : session is! KubernetesPreviewSession)
        'capabilityUnavailable',
      if (workspaceAction == null && policy.longTermRetention)
        'longTermRetention',
      if (operationPending) 'operationPending',
      if (namespaceInUse) 'workspaceInUse',
      if (extraReadFailed) 'inventoryIncomplete',
      if (namespace.metadata['deletionTimestamp'] != null ||
          namespace.status['phase'] == 'Terminating')
        'namespaceTerminating',
    ];
    if (protections.isEmpty) {
      try {
        final distinct = <String, _CleanupKubeObject>{};
        for (final item in [
          ...objects,
          ...await _additionalObjects(session, namespace.name),
        ]) {
          final prior = distinct.putIfAbsent(item.uid, () => item);
          if (prior.kind != item.kind ||
              prior.name != item.name ||
              jsonEncode(prior.owners.toList()) !=
                  jsonEncode(item.owners.toList())) {
            throw const FormatException();
          }
        }
        objects = distinct.values.toList();
        // Validate all references before considering any foreground deletion.
        for (final item in objects) {
          for (final owner in item.owners) {
            _text(owner['name']);
            _text(owner['kind']);
            _text(owner['uid']);
          }
          item.references;
        }
        final raw = await session.get('/api/v1/namespaces/${namespace.name}');
        if (_object(raw['metadata'])['uid'] != namespace.uid) {
          protections.add('namespaceChanged');
        }
      } on Object {
        protections.add('inventoryIncomplete');
      }
    }
    const pausableKinds = {'Deployment', 'StatefulSet', 'CronJob'};
    const scalableKinds = {'Deployment', 'StatefulSet'};
    for (final item in registered) {
      if (workspaceAction != null && !pausableKinds.contains(item.kind)) {
        continue;
      }
      final id = 'kubernetes:${item.uid}';
      final reasons = [...protections];
      final children = <_CleanupKubeObject>[];
      final dependsOn = <String>{};
      Uri? route;
      String? sourceDigest;
      final workspaceVolumes = <Map<String, String>>[];
      if (reasons.isEmpty) {
        if (pending.contains(id) && !executing) reasons.add('deletePending');
        if (item.metadata['deletionTimestamp'] != null) {
          reasons.add('terminating');
        }
        if (item.owners.isNotEmpty) reasons.add('externalController');
        if (scalableKinds.contains(item.kind) &&
            item.spec['replicas'] == 0 &&
            workspaceAction != WorkspacePowerAction.resume) {
          reasons.add('scaledZero');
        }
        if (item.kind == 'CronJob' &&
            workspaceAction == WorkspacePowerAction.pause &&
            item.spec['suspend'] == true) {
          reasons.add('scaledZero');
        }
        if (workspaceAction case final action?) {
          final generation = item.metadata['generation'];
          if (item.kind == 'CronJob') {
            final suspended = item.spec['suspend'] == true;
            if (generation is! int ||
                generation < 1 ||
                (action == WorkspacePowerAction.resume
                    ? !suspended
                    : suspended)) {
              reasons.add('replicasUnverified');
            }
          } else {
            final replicas = item.spec['replicas'];
            if (replicas is! int ||
                generation is! int ||
                generation < 1 ||
                (action == WorkspacePowerAction.resume
                    ? replicas != 0
                    : replicas <= 0) ||
                (item.kind == 'Deployment' && item.spec['paused'] == true) ||
                !_deploymentScaleObserved(item, generation, replicas)) {
              reasons.add('replicasUnverified');
            }
          }
        }
        if (item.kind == 'Service' &&
            ((item.spec['type'] ?? 'ClusterIP') != 'ClusterIP' ||
                _optionalObject(item.spec['selector']).isEmpty)) {
          reasons.add('serviceUseUnknown');
        }
        final seen = {item.uid};
        for (var index = 0; index <= children.length; index++) {
          final parent = index == 0 ? item : children[index - 1];
          for (final child in objects.where(
            (row) => row.owners.any((owner) => owner['uid'] == parent.uid),
          )) {
            final owner = child.owners.singleOrNull;
            final (expectedKinds, expectedApi) = switch (parent.kind) {
              'Deployment' => (const {'ReplicaSet'}, 'apps/v1'),
              'ReplicaSet' => (const {'Pod'}, 'apps/v1'),
              'StatefulSet' => (const {'Pod', 'ControllerRevision'}, 'apps/v1'),
              'DaemonSet' => (const {'Pod', 'ControllerRevision'}, 'apps/v1'),
              'CronJob' => (const {'Job'}, 'batch/v1'),
              'Job' => (const {'Pod'}, 'batch/v1'),
              'Service' => (const {'EndpointSlice'}, 'v1'),
              _ => (const <String>{}, ''),
            };
            if (!expectedKinds.contains(child.kind) ||
                owner == null ||
                owner['name'] != parent.name ||
                owner['kind'] != parent.kind ||
                owner['apiVersion'] != expectedApi ||
                owner['controller'] != true ||
                !seen.add(child.uid)) {
              reasons.add(
                child.kind == 'PersistentVolumeClaim' ||
                        child.kind == 'PersistentVolume' ||
                        child.kind == 'StatefulSet'
                    ? 'statefulStorageCascadeUnverified'
                    : 'cascadeUnverified',
              );
              continue;
            }
            children.add(child);
          }
        }
        if (item.kind == 'CronJob') {
          if (_array(item.status['active'] ?? const []).isNotEmpty ||
              children.any(
                (child) => child.kind == 'Job' && _isActiveJob(child),
              )) {
            reasons.add('workspaceInUse');
          }
          for (final child in children.where((row) => row.kind == 'Job')) {
            if (runs.any(
              (run) =>
                  run.targetId == target &&
                  run.namespaceUid == namespace.uid &&
                  run.jobUid == child.uid &&
                  run.keep,
            )) {
              reasons.add('keep');
            }
          }
        }
        if (item.kind == 'PersistentVolumeClaim') {
          // PVCs stay retained in B-level workspace release; deletion requires
          // C-level deep cleanup with per-volume confirmation.
          reasons.add('persistentData');
          if (item.owners.isNotEmpty) {
            reasons.add('statefulStorageCascadeUnverified');
          }
          if (item.spec['dataSource'] != null ||
              item.spec['dataSourceRef'] != null ||
              !_verifiedBackingVolume(item, objects, namespace.name) ||
              (_optionalText(item.spec['volumeName']) != null &&
                  _claimReclaimPolicy(item, objects) != 'Retain')) {
            reasons.add('storageCascadeUnverified');
          }
        } else if ([item, ...children].any(_releaseHasUnsafeStorage)) {
          reasons.add(
            item.kind == 'StatefulSet'
                ? 'statefulStorageCascadeUnverified'
                : 'storageCascadeUnverified',
          );
        }
        if (workspaceAction == WorkspacePowerAction.resume &&
            item.kind != 'CronJob' &&
            children.any((child) => child.kind == 'Pod')) {
          reasons.add('podExitUnverified');
        }
        final claims = item.kind == 'PersistentVolumeClaim'
            ? const <String>{}
            : {
                for (final participant in [item, ...children])
                  for (final (kind, name) in participant.references)
                    if (kind == 'PersistentVolumeClaim') name,
              };
        for (final claim in claims) {
          final pvc = objects
              .where(
                (row) =>
                    row.kind == 'PersistentVolumeClaim' && row.name == claim,
              )
              .singleOrNull;
          if (pvc == null ||
              pvc.owners.isNotEmpty ||
              pvc.metadata['deletionTimestamp'] != null ||
              !_verifiedBackingVolume(pvc, objects, namespace.name)) {
            reasons.add('storageCascadeUnverified');
          }
        }
        switch (item.kind) {
          case 'Service':
            var hasSelectedWorkload = false;
            for (final consumer in objects) {
              if (consumer == item || children.contains(consumer)) continue;
              if (consumer.references.contains(('Service', item.name))) {
                final root = _registeredRoot(consumer, objects, registered);
                if (root != null &&
                    const {
                      'Ingress',
                      'Deployment',
                      'StatefulSet',
                      'DaemonSet',
                      'CronJob',
                    }.contains(root.kind)) {
                  dependsOn.add('kubernetes:${root.uid}');
                } else {
                  reasons.add('serviceReferenced');
                }
              }
              if (!_selects(item, consumer)) continue;
              final root = _workloadOwner(consumer, objects);
              if (root == null || !registered.contains(root)) {
                reasons.add('sharedService');
              } else {
                hasSelectedWorkload = true;
                dependsOn.add('kubernetes:${root.uid}');
              }
            }
            final slices = objects.where(
              (row) =>
                  row.kind == 'EndpointSlice' &&
                  _optionalObject(
                        row.metadata['labels'],
                      )['kubernetes.io/service-name'] ==
                      item.name,
            );
            if (slices.any((slice) => !children.contains(slice))) {
              reasons.add('sharedService');
            }
            if (!hasSelectedWorkload &&
                (slices.any(
                      (slice) =>
                          _array(slice.raw['endpoints'] ?? const []).isNotEmpty,
                    ) ||
                    objects.any(
                      (row) =>
                          row.kind == 'Endpoints' &&
                          row.name == item.name &&
                          _array(row.raw['subsets'] ?? const []).isNotEmpty,
                    ))) {
              reasons.add('dependentEndpoints');
            }
          case 'ConfigMap' || 'Secret' || 'PersistentVolumeClaim':
            for (final consumer in objects) {
              if (consumer == item || children.contains(consumer)) continue;
              if (!consumer.references.contains((item.kind, item.name))) {
                continue;
              }
              final root = _registeredRoot(consumer, objects, registered);
              if (root == null) {
                reasons.add('referencedByWorkload');
              } else {
                dependsOn.add('kubernetes:${root.uid}');
              }
            }
          case 'Ingress':
            for (final (refKind, refName) in item.references) {
              if (refKind != 'Service') continue;
              final service = objects
                  .where((row) => row.kind == 'Service' && row.name == refName)
                  .singleOrNull;
              if (service != null) {
                if (!registered.contains(service)) {
                  reasons.add('sharedService');
                } else if (workspaceAction == null) {
                  coRetainTargets
                      .putIfAbsent('kubernetes:${item.uid}', () => <String>{})
                      .add('kubernetes:${service.uid}');
                }
              }
            }
          case 'HorizontalPodAutoscaler':
            final ref = _optionalObject(item.spec['scaleTargetRef']);
            final targetKind = _optionalText(ref['kind']);
            final targetName = _optionalText(ref['name']);
            if (targetKind == null || targetName == null) {
              reasons.add('exclusiveUseUnknown');
            } else {
              final targetObject = objects
                  .where(
                    (row) => row.kind == targetKind && row.name == targetName,
                  )
                  .singleOrNull;
              if (targetObject != null) {
                final targetRoot = _registeredRoot(
                  targetObject,
                  objects,
                  registered,
                );
                if (targetRoot == null) {
                  reasons.add('externalController');
                } else if (workspaceAction == null) {
                  coRetainTargets
                      .putIfAbsent('kubernetes:${item.uid}', () => <String>{})
                      .add('kubernetes:${targetRoot.uid}');
                }
              }
            }
          default:
            for (final service in objects.where(
              (row) => row.kind == 'Service',
            )) {
              final selected = [
                item,
                ...children,
              ].any((workload) => _selects(service, workload));
              final headlessTarget =
                  item.kind == 'StatefulSet' &&
                  item.spec['serviceName'] == service.name;
              if (!selected && !headlessTarget) continue;
              if (!registered.contains(service)) {
                reasons.add('sharedService');
                continue;
              }
              for (final reference in objects) {
                if (reference.references.contains(('Service', service.name))) {
                  if (reference == item || children.contains(reference)) {
                    continue;
                  }
                  if (reference.kind == 'Ingress' &&
                      workspaceAction == null &&
                      registered.contains(reference)) {
                    dependsOn.add('kubernetes:${reference.uid}');
                    continue;
                  }
                  reasons.add('sharedService');
                }
                if (_selects(service, reference) &&
                    _workloadOwner(reference, objects) != item) {
                  reasons.add('sharedService');
                }
              }
            }
            for (final hpa in objects.where(
              (row) =>
                  row.kind == 'HorizontalPodAutoscaler' &&
                  _optionalObject(row.spec['scaleTargetRef'])['kind'] ==
                      item.kind &&
                  _optionalObject(row.spec['scaleTargetRef'])['name'] ==
                      item.name,
            )) {
              if (workspaceAction == null && registered.contains(hpa)) {
                dependsOn.add('kubernetes:${hpa.uid}');
              } else {
                reasons.add('externalController');
              }
            }
        }
        final registration = registrations[(item.kind, item.name, item.uid)]!;
        final source = await _releaseSource(
          registration,
          directory,
          namespace.name,
          item,
          captureDigest: workspaceAction != null || preauthorized,
        );
        route = source?.route;
        sourceDigest = source?.digest;
        if (workspaceAction == null && source != null) {
          for (final name
              in (claims.intersection(source.claims).toList()..sort())) {
            final claim = objects
                .where(
                  (row) =>
                      row.kind == 'PersistentVolumeClaim' && row.name == name,
                )
                .singleOrNull;
            if (claim == null) continue;
            final volume = objects
                .where(
                  (row) =>
                      row.kind == 'PersistentVolume' &&
                      row.name == claim.spec['volumeName'],
                )
                .singleOrNull;
            if (volume != null) {
              workspaceVolumes.add({
                'reference': name,
                'identity': claim.uid,
                'volumeName': volume.name,
                'volumeIdentity': volume.uid,
              });
            }
          }
        }
        if (source == null || (route == null && preauthorized)) {
          reasons.add('exclusiveUseUnknown');
        }
        if (_optionalText(item.metadata['resourceVersion']) == null) {
          reasons.add('identityUnverified');
        }
      }
      final row =
          _kubeRow(
            item,
            namespace,
            target,
            ownership: 'workspace',
            directory: directory,
            reasons: reasons.isEmpty ? ['eligible'] : reasons.toSet().toList(),
            references: [
              for (final (kind, name) in item.references) '$kind/$name',
            ],
            cascade: [
              ...children.map((child) => child.display),
              if (item.kind == 'StatefulSet' &&
                  _array(item.spec['volumeClaimTemplates'] ?? const [])
                      .isNotEmpty)
                'persistentVolumeClaims',
              if (item.kind == 'PersistentVolumeClaim')
                'boundPersistentVolumeAndBackingData',
            ],
          )..addAll({
            'id': id,
            'dependsOn': dependsOn.toList()..sort(),
            'action': reasons.isEmpty
                ? switch (workspaceAction) {
                    WorkspacePowerAction.pause =>
                      item.kind == 'CronJob'
                          ? 'suspendCronJob'
                          : 'scaleDeploymentToZero',
                    WorkspacePowerAction.resume =>
                      item.kind == 'CronJob'
                          ? 'resumeCronJob'
                          : 'restoreDeploymentReplicas',
                    null => 'drainAndDeleteKubernetesObject',
                  }
                : 'retain',
            if (item.kind == 'PersistentVolumeClaim')
              'reclaimPolicy': _claimReclaimPolicy(item, objects),
            if (workspaceAction != null) ..._workloadPowerState(item),
            'sourceDigest': ?sourceDigest,
            if (workspaceVolumes.isNotEmpty)
              'workspaceVolumes': workspaceVolumes,
            if (workspaceAction == WorkspacePowerAction.pause &&
                item.kind != 'CronJob')
              'originalReplicas': item.spec['replicas'],
            if (workspaceAction == WorkspacePowerAction.pause &&
                item.kind == 'CronJob')
              'originalSuspend': item.spec['suspend'] == true,
            'children': [
              for (final child
                  in children..sort((a, b) => a.uid.compareTo(b.uid)))
                {
                  'kind': child.kind,
                  'reference': child.name,
                  'identity': child.uid,
                },
            ],
          });
      if (reasons.isEmpty &&
          route != null &&
          workspaceAction != WorkspacePowerAction.resume &&
          !await readWorkspaceDrain(
            route,
            _releaseDrainIdentity(row),
            requireTaskEnd: preauthorized,
          )) {
        final reason = preauthorized
            ? 'taskEndUnverified'
            : 'exclusiveUseUnknown';
        row.addAll({
          'action': 'retain',
          'reason': reason,
          'reasons': [reason],
        });
      }
      // Only the in-memory approval snapshot needs the endpoint.
      if (row['reason'] == 'eligible' && route != null) {
        row['drainUrl'] = route.toString();
      }
      rows.add(row);
    }
  }
}

Future<({Uri? route, String? digest, Set<String> claims})?> _releaseSource(
  KubernetesServiceOwnership registration,
  String directory,
  String namespace,
  _CleanupKubeObject live, {
  required bool captureDigest,
}) async {
  const annotation = 'io.ghost233.gcm.rollout.url';
  try {
    final config = await KubernetesProjectConfig.load(
      directory,
      registration.files,
    );
    if (config.namespaceFor(namespace) != namespace) return null;
    final item = config.documents.singleWhere(
      (item) =>
          item.kind.label == registration.kind &&
          item.name == registration.name,
    );
    final sourceUrl = _optionalText(
      _optionalObject(
        _object(item.body['metadata'])['annotations'],
      )[annotation],
    );
    if (_optionalObject(live.metadata['annotations'])[annotation] !=
        sourceUrl) {
      return null;
    }
    final route = sourceUrl == null ? null : workspaceDrainUri(sourceUrl);
    if (sourceUrl != null && route == null) return null;
    final spec = _optionalObject(item.body['spec']);
    final template = item.kind == KubernetesKind.cronJob
        ? _optionalObject(
            _optionalObject(
              _optionalObject(spec['jobTemplate'])['spec'],
            )['template'],
          )
        : _optionalObject(spec['template']);
    return (
      route: route,
      claims: _podClaimNames(_optionalObject(template['spec'])),
      digest: captureDigest
          ? sha256
                .convert(
                  utf8.encode(
                    jsonEncode(
                      config.documents.map((doc) => doc.body).toList(),
                    ),
                  ),
                )
                .toString()
          : null,
    );
  } on Object {
    return null;
  }
}

Set<String> _podClaimNames(Map<String, dynamic> podSpec) => {
  for (final volume in _array(podSpec['volumes'] ?? const []).map(_object))
    if (_optionalObject(volume['persistentVolumeClaim'])['claimName']
        case final String name)
      name,
};

bool _releaseHasUnsafeStorage(_CleanupKubeObject item) {
  if (item.kind == 'PersistentVolumeClaim') return true;
  if (item.kind == 'StatefulSet') {
    if (_array(item.spec['volumeClaimTemplates'] ?? const []).isNotEmpty) {
      return true;
    }
    final retention = _optionalObject(
      item.spec['persistentVolumeClaimRetentionPolicy'],
    );
    if (retention['whenDeleted'] == 'Delete' ||
        retention['whenScaled'] == 'Delete') {
      return true;
    }
  }
  final spec = _optionalObject(item.podTemplate['spec']);
  return _array(spec['volumes'] ?? const [])
      .map(_object)
      .any((volume) => volume.containsKey('ephemeral'));
}

String? _claimReclaimPolicy(
  _CleanupKubeObject pvc,
  List<_CleanupKubeObject> objects,
) {
  final name = _optionalText(pvc.spec['volumeName']);
  if (name == null) return null;
  final volume = objects
      .where((row) => row.kind == 'PersistentVolume' && row.name == name)
      .singleOrNull;
  return volume == null
      ? null
      : _optionalText(volume.spec['persistentVolumeReclaimPolicy']);
}

bool _isActiveJob(_CleanupKubeObject job) {
  if (job.metadata['deletionTimestamp'] != null) return true;
  final active = job.status['active'];
  if (active is int && active > 0) return true;
  final conditions = _array(job.status['conditions'] ?? const []).map(_object);
  final finished = conditions.any(
    (condition) =>
        (condition['type'] == 'Complete' || condition['type'] == 'Failed') &&
        condition['status'] == 'True',
  );
  return !finished && _optionalText(job.status['completionTime']) == null;
}

bool _verifiedBackingVolume(
  _CleanupKubeObject pvc,
  List<_CleanupKubeObject> objects,
  String namespace,
) {
  final name = _optionalText(pvc.spec['volumeName']);
  if (name == null) return pvc.status['phase'] == 'Pending';
  final volume = objects
      .where((row) => row.kind == 'PersistentVolume' && row.name == name)
      .singleOrNull;
  if (volume == null ||
      volume.owners.isNotEmpty ||
      volume.metadata['deletionTimestamp'] != null) {
    return false;
  }
  final claim = _optionalObject(volume.spec['claimRef']);
  return claim['uid'] == pvc.uid &&
      claim['name'] == pvc.name &&
      claim['namespace'] == namespace &&
      const {
        'Retain',
        'Delete',
        'Recycle',
      }.contains(volume.spec['persistentVolumeReclaimPolicy']);
}

bool _selects(_CleanupKubeObject service, _CleanupKubeObject workload) {
  final selector = _optionalObject(service.spec['selector']);
  final labels = _optionalObject(
    _optionalObject(workload.podTemplate['metadata'])['labels'],
  );
  return selector.isNotEmpty &&
      selector.entries.every(
        (entry) => entry.value is String && labels[entry.key] == entry.value,
      );
}

_CleanupKubeObject? _workloadOwner(
  _CleanupKubeObject item,
  List<_CleanupKubeObject> objects,
) {
  _CleanupKubeObject? owner(
    _CleanupKubeObject child,
    String kind,
    String apiVersion,
  ) {
    final reference = child.owners.singleOrNull;
    if (reference == null ||
        reference['controller'] != true ||
        reference['kind'] != kind ||
        reference['apiVersion'] != apiVersion) {
      return null;
    }
    return objects
        .where(
          (row) =>
              row.kind == kind &&
              row.uid == reference['uid'] &&
              row.name == reference['name'],
        )
        .singleOrNull;
  }

  return switch (item.kind) {
    'Deployment' || 'StatefulSet' || 'DaemonSet' || 'CronJob' => item,
    'ReplicaSet' => owner(item, 'Deployment', 'apps/v1'),
    'Job' => owner(item, 'CronJob', 'batch/v1'),
    'Pod' =>
      owner(item, 'StatefulSet', 'apps/v1') ??
          owner(item, 'DaemonSet', 'apps/v1') ??
          switch (owner(item, 'ReplicaSet', 'apps/v1')) {
            final replicaSet? => owner(replicaSet, 'Deployment', 'apps/v1'),
            null => switch (owner(item, 'Job', 'batch/v1')) {
              final job? => owner(job, 'CronJob', 'batch/v1'),
              null => null,
            },
          },
    _ => null,
  };
}

_CleanupKubeObject? _registeredRoot(
  _CleanupKubeObject consumer,
  List<_CleanupKubeObject> objects,
  List<_CleanupKubeObject> registered,
) {
  if (registered.contains(consumer)) return consumer;
  final root = _workloadOwner(consumer, objects);
  return root != null && registered.contains(root) ? root : null;
}

Future<List<_CleanupKubeObject>> _additionalObjects(
  KubernetesReadSession session,
  String namespace,
) async {
  const skippedGroups = {
    'events.k8s.io',
    'metrics.k8s.io',
    'coordination.k8s.io',
    'discovery.k8s.io',
    'authorization.k8s.io',
    'authentication.k8s.io',
  };
  const skippedResources = {'events', 'secrets', 'leases'};
  final groups = _array((await session.get('/apis'))['groups']).map(_object);
  final versions = <String>{'/api/v1'};
  for (final group in groups) {
    final groupName = _optionalText(group['name']);
    if (groupName != null && skippedGroups.contains(groupName)) continue;
    for (final version in _array(group['versions']).map(_object)) {
      versions.add('/apis/${_text(version['groupVersion'])}');
    }
  }
  final safePath = RegExp(r'^/apis/[a-z0-9.-]+/v[a-z0-9]+$');
  final safeCollection = RegExp(r'^[a-z][a-z0-9-]*$');
  final objects = <_CleanupKubeObject>[];
  for (final version in versions) {
    if (version != '/api/v1' && !safePath.hasMatch(version)) {
      throw const FormatException();
    }
    final resources = _array((await session.get(version))['resources'])
        .map(_object);
    for (final info in resources) {
      final resource = _text(info['name']);
      if (resource.contains('/') ||
          info['namespaced'] != true ||
          skippedResources.contains(resource)) {
        continue;
      }
      final verbs = _array(info['verbs']);
      if (!verbs.contains('list')) {
        // Virtual resources such as bindings cannot be deleted by GC. A
        // deletable API resource whose owner references are unreadable blocks release.
        if (verbs.contains('delete') || verbs.contains('deletecollection')) {
          throw const FormatException();
        }
        continue;
      }
      final kind = _text(info['kind']);
      if (!safeCollection.hasMatch(resource)) throw const FormatException();
      if (_cleanupCollections.contains((kind, version, resource))) continue;
      for (final raw in await KubernetesService._list(
        session,
        '$version/namespaces/$namespace/$resource',
      )) {
        final item = _CleanupKubeObject(kind, raw);
        if (item.metadata['namespace'] != namespace) {
          throw const FormatException();
        }
        objects.add(item);
      }
    }
  }
  return objects;
}

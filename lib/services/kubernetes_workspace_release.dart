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
    for (final row in inspection.rows) {
      if (row['reason'] == 'eligible') {
        final dependsOn = (row['dependsOn'] as List).cast<String>();
        if (dependsOn.every(possible.contains) && unavailable.isEmpty) {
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
    'Pod' => ('/api/v1', 'pods'),
    'Service' => ('/api/v1', 'services'),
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

  Future<void> considerNamespace(
    KubernetesReadSession session,
    _CleanupKubeObject namespace,
    List<_CleanupKubeObject> objects,
    List<KubernetesTestRun> runs,
    List<JointTestGroup> groups,
    String? directoryProtection,
  ) async {
    final target = session.target.id;
    final registrations = {
      for (final record in ownerships)
        if (record.targetId == target &&
            record.namespaceUid == namespace.uid &&
            (record.kind == 'Deployment' || record.kind == 'Service'))
          (record.kind, record.name, record.uid): record,
    };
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
    for (final item in registered) {
      if (workspaceAction != null && item.kind != 'Deployment') continue;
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
        if (item.kind == 'Deployment' &&
            item.spec['replicas'] == 0 &&
            workspaceAction != WorkspacePowerAction.resume) {
          reasons.add('scaledZero');
        }
        if (workspaceAction case final action?) {
          final replicas = item.spec['replicas'];
          final generation = item.metadata['generation'];
          if (replicas is! int ||
              generation is! int ||
              generation < 1 ||
              (action == WorkspacePowerAction.resume
                  ? replicas != 0
                  : replicas <= 0) ||
              item.spec['paused'] == true ||
              !_deploymentScaleObserved(item, generation, replicas)) {
            reasons.add('replicasUnverified');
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
            final expectedKind = switch (parent.kind) {
              'Deployment' => 'ReplicaSet',
              'ReplicaSet' => 'Pod',
              'Service' => 'EndpointSlice',
              _ => null,
            };
            final expectedApi = parent.kind == 'Service' ? 'v1' : 'apps/v1';
            if (child.kind != expectedKind ||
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
        if ([item, ...children].any(_releaseHasUnsafeStorage)) {
          reasons.add('storageCascadeUnverified');
        }
        if (workspaceAction == WorkspacePowerAction.resume &&
            children.any((child) => child.kind == 'Pod')) {
          reasons.add('podExitUnverified');
        }
        final claims = {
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
        if (item.kind == 'Service') {
          for (final consumer in objects) {
            if (consumer.references.contains(('Service', item.name))) {
              reasons.add('serviceReferenced');
            }
            if (!_selects(item, consumer)) continue;
            final root = _deploymentOwner(consumer, objects);
            if (root == null || !registered.contains(root)) {
              reasons.add('sharedService');
            } else {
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
          if (dependsOn.isEmpty &&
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
        } else {
          for (final service in objects.where((row) => row.kind == 'Service')) {
            if (![
              item,
              ...children,
            ].any((workload) => _selects(service, workload))) {
              continue;
            }
            if (!registered.contains(service) ||
                objects.any(
                  (reference) =>
                      reference.references.contains((
                        'Service',
                        service.name,
                      )) ||
                      (_selects(service, reference) &&
                          _deploymentOwner(reference, objects) != item),
                )) {
              reasons.add('sharedService');
            }
          }
          if (objects.any(
            (row) =>
                row.kind == 'HorizontalPodAutoscaler' &&
                _optionalObject(row.spec['scaleTargetRef'])['kind'] ==
                    item.kind &&
                _optionalObject(row.spec['scaleTargetRef'])['name'] ==
                    item.name,
          )) {
            reasons.add('externalController');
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
            cascade: children.map((child) => child.display).toList(),
          )..addAll({
            'id': id,
            'dependsOn': dependsOn.toList()..sort(),
            'action': reasons.isEmpty
                ? switch (workspaceAction) {
                    WorkspacePowerAction.pause => 'scaleDeploymentToZero',
                    WorkspacePowerAction.resume => 'restoreDeploymentReplicas',
                    null => 'drainAndDeleteKubernetesObject',
                  }
                : 'retain',
            if (workspaceAction != null) ..._deploymentPowerState(item),
            'sourceDigest': ?sourceDigest,
            if (workspaceVolumes.isNotEmpty)
              'workspaceVolumes': workspaceVolumes,
            if (workspaceAction == WorkspacePowerAction.pause)
              'originalReplicas': item.spec['replicas'],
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
    return (
      route: route,
      claims: _podClaimNames(
        _optionalObject(
          _optionalObject(_object(item.body['spec'])['template'])['spec'],
        ),
      ),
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
  final spec = _optionalObject(item.podTemplate['spec']);
  return _array(spec['volumes'] ?? const [])
      .map(_object)
      .any((volume) => volume.containsKey('ephemeral'));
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

_CleanupKubeObject? _deploymentOwner(
  _CleanupKubeObject item,
  List<_CleanupKubeObject> objects,
) {
  _CleanupKubeObject? owner(_CleanupKubeObject child, String kind) {
    final reference = child.owners.singleOrNull;
    if (reference == null ||
        reference['controller'] != true ||
        reference['kind'] != kind ||
        reference['apiVersion'] != 'apps/v1') {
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
    'Deployment' => item,
    'ReplicaSet' => owner(item, 'Deployment'),
    'Pod' => _podDeployment(item, owner),
    _ => null,
  };
}

_CleanupKubeObject? _podDeployment(
  _CleanupKubeObject pod,
  _CleanupKubeObject? Function(_CleanupKubeObject, String) owner,
) {
  final replicaSet = owner(pod, 'ReplicaSet');
  return replicaSet == null ? null : owner(replicaSet, 'Deployment');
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

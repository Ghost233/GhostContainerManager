part of 'kubernetes_service.dart';

const _exclusiveClaimAnnotation = 'io.ghost233.gcm.cleanup.exclusive';
const _pvcProtectionFinalizer = 'kubernetes.io/pvc-protection';
const _claimCollection = '/api/v1/persistentvolumeclaims';
const _volumeCollection = '/api/v1/persistentvolumes';
const _storageApi = '/apis/storage.k8s.io/v1';
const _snapshotGroup = 'snapshot.storage.k8s.io';

extension KubernetesDeepCleanup on KubernetesService {
  Future<KubernetesWorkspaceReleaseReport> assessKubernetesDeepCleanup(
    String directory,
  ) async {
    try {
      return await _read((session) => _inspectDeepClaims(session, directory));
    } on Object {
      return (
        candidates: <Map<String, Object?>>[],
        retained: <Map<String, Object?>>[],
        unavailable: <Map<String, Object?>>[
          {
            'engine': 'kubernetes',
            'reference': 'PersistentVolumeClaim',
            'reason': 'inventoryIncomplete',
            'action': 'retain',
          },
        ],
        unassociated: <Map<String, Object?>>[],
      );
    }
  }

  Future<KubernetesWorkspaceReleaseReport> _inspectDeepClaims(
    KubernetesReadSession session,
    String directory, {
    bool executing = false,
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw KubernetesService._registryUnavailable;
    final path = await KubernetesService._canonicalWorkspace(
      registry,
      directory,
    );
    final target = session.target.id;
    final registrations = await registry.kubernetesNamespaceRegistrations(path);
    final expected = (registrations[target] ?? const []).toSet();
    final retained = <Map<String, Object?>>[];
    final candidates = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[
      for (final entry in registrations.entries)
        if (entry.key != target)
          for (final uid in entry.value)
            {
              'engine': 'kubernetes',
              'namespaceUid': uid,
              'reason': 'targetChanged',
            },
    ];
    final result = (
      candidates: candidates,
      retained: retained,
      unavailable: unavailable,
      unassociated: <Map<String, Object?>>[],
    );
    if (expected.isEmpty) return result;
    final identity = await registry.directoryIdentity(path);
    final policy = await registry.cleanupPolicy(path);
    final receipts = await registry.retainedCleanupRecords(path);
    final pending = (await registry.pendingIntents()).any(
      (intent) => intent.directory == path,
    );
    final runs = await registry.kubernetesTestRuns(path, includeHistory: true);
    final groups = await Future.wait(
      (await registry.kubernetesJointTestGroups()).map(
        registry.kubernetesJointTestGroup,
      ),
    );
    final namespaces = (await _deepList(
      session,
      'Namespace',
      '/api/v1/namespaces',
    )).where((namespace) => expected.remove(namespace.uid)).toList();
    if (expected.isNotEmpty || groups.contains(null)) {
      throw const FormatException();
    }
    final claims = await _deepList(
      session,
      'PersistentVolumeClaim',
      _claimCollection,
    );
    if (claims.isEmpty) return result;
    final volumes = await _deepList(
      session,
      'PersistentVolume',
      _volumeCollection,
    );
    final attachments = await _deepList(
      session,
      'VolumeAttachment',
      '$_storageApi/volumeattachments',
    );
    final snapshots = await _deepSnapshots(session);
    for (final namespace in namespaces) {
      final name = namespace.name;
      await _assertWorkspaceNamespace(
        session,
        "/api/v1/namespaces/$name",
        name,
        path,
        namespace.uid,
      );
      final scoped = claims.where(
        (claim) => claim.metadata['namespace'] == name,
      );
      if (scoped.isEmpty) continue;
      final workloads = <_CleanupKubeObject>[
        for (final (kind, api, plural) in _cleanupCollections)
          if (kind != 'PersistentVolumeClaim')
            ...await _deepList(
              session,
              kind,
              '$api/namespaces/$name/$plural',
              namespace: name,
            ),
        ...await _additionalObjects(session, name),
      ];
      final guard = await registry.kubernetesRegistrationProtection(
        target,
        namespace.uid,
        identity,
        missing: false,
      );
      final protections = [
        ?guard,
        if (session is! KubernetesReleaseDeleteSession) 'capabilityUnavailable',
        if (policy.longTermRetention) 'longTermRetention',
        if (pending ||
            !executing && await registry.kubernetesNamespaceBusy(target, name))
          'operationPending',
        if (runs.any(
              (run) =>
                  run.targetId == target &&
                  run.namespaceUid == namespace.uid &&
                  !run.finished,
            ) ||
            groups.whereType<JointTestGroup>().any(
              (group) =>
                  group.targetId == target &&
                  group.members.any(
                    (member) => member.namespaceUid == namespace.uid,
                  ),
            ))
          'workspaceInUse',
        if (workloads.any(
          (row) => _cleanupCollections.any((entry) => entry.$1 == row.kind),
        ))
          'workspaceInUse',
      ];
      for (final claim in scoped) {
        final volumeName = _optionalText(claim.spec['volumeName']);
        final volume = volumes
            .where((row) => row.name == volumeName)
            .singleOrNull;
        final id = 'kubernetes:${claim.uid}';
        final evidence = receipts
            .where(
              (row) =>
                  row.directoryIdentity == identity &&
                  row.kubernetesTarget?['kind'] == 'Deployment' &&
                  row.kubernetesTarget?['targetId'] == target &&
                  row.kubernetesTarget?['namespaceUid'] == namespace.uid &&
                  {
                    RetainedCleanupStatus.deleted,
                    RetainedCleanupStatus.alreadyAbsent,
                  }.contains(row.outcome.status) &&
                  volume != null &&
                  (row.workspaceVolumes ?? const []).any(
                    (mount) =>
                        mount['reference'] == claim.name &&
                        mount['identity'] == claim.uid &&
                        mount['volumeName'] == volume.name &&
                        mount['volumeIdentity'] == volume.uid,
                  ),
            )
            .toList();
        final exclusive =
            evidence.isNotEmpty &&
            _optionalObject(
                  claim.metadata['annotations'],
                )[_exclusiveClaimAnnotation] ==
                'true';
        final referencedBy = _deepClaimReferences(
          claim,
          name,
          volume,
          claims,
          workloads,
          attachments,
        );
        final relatedSnapshots = _deepSnapshotReferences(
          claim,
          name,
          volume,
          snapshots,
        );
        final backingVerified =
            volume != null &&
            await _deepBackingVerified(session, claim, volume, volumes, name);
        final finalizers = _deepFinalizers(claim);
        final reasons = [
          ...protections,
          if (!exclusive) 'exclusiveOwnershipUnverified',
          if (!executing &&
              receipts.any(
                (row) => row.id == id && row.outcome.status.needsReadback,
              ))
            'deletePending',
          if (claim.metadata['deletionTimestamp'] != null) 'terminating',
          if (claim.owners.isNotEmpty ||
              finalizers.any((item) => item != _pvcProtectionFinalizer))
            'controllerRelationship',
          if (!finalizers.contains(_pvcProtectionFinalizer))
            'pvcProtectionUnverified',
          if (referencedBy.isNotEmpty) 'referencedByWorkload',
          if (relatedSnapshots.isNotEmpty ||
              claim.spec['dataSource'] != null ||
              claim.spec['dataSourceRef'] != null)
            'snapshotOrDataSourceProtected',
          if (_optionalText(claim.metadata['resourceVersion']) == null ||
              !backingVerified)
            'backingVolumeUnverified',
        ];
        final eligible = reasons.isEmpty;
        final row =
            _kubeRow(
              claim,
              namespace,
              target,
              ownership: exclusive ? 'workspace' : 'unassociated',
              directory: path,
              reasons: eligible ? ['eligible'] : reasons.toSet().toList(),
              references: referencedBy,
            )..addAll({
              'id': id,
              'action': eligible ? 'deletePersistentVolumeClaim' : 'retain',
              'volumeName': ?volumeName,
              'volumeIdentity': ?volume?.uid,
              'volumeResourceVersion': ?volume?.metadata['resourceVersion'],
              'backingIdentity': ?_deepBackingIdentity(volume),
              'reclaimPolicy': ?volume?.spec['persistentVolumeReclaimPolicy'],
              'pvc': {
                'reference': claim.name,
                'identity': claim.uid,
                'phase': claim.status['phase'],
              },
              if (volume != null)
                'pv': {
                  'reference': volume.name,
                  'identity': volume.uid,
                  'phase': volume.status['phase'],
                },
              'snapshots': relatedSnapshots,
              'previousMounts': {
                for (final receipt in evidence)
                  '${receipt.kubernetesTarget?['kind']}/${receipt.reference} · ${receipt.id}',
              }.toList()..sort(),
              'recoverability': 'unverified',
              'dataEffect': backingVerified
                  ? 'persistentVolumeRetainPolicy'
                  : 'unknown',
              'workloadReceipts':
                  (evidence.map((row) => row.planId).toSet().toList()..sort()),
            });
        (eligible ? candidates : retained).add(row);
      }
      await _assertWorkspaceNamespace(
        session,
        "/api/v1/namespaces/$name",
        name,
        path,
        namespace.uid,
      );
    }
    if (await registry.directoryIdentity(path) != identity) {
      throw const FormatException();
    }
    if (unavailable.isNotEmpty) {
      for (final row in candidates) {
        retained.add(
          row..addAll({
            'action': 'retain',
            'reason': 'inventoryIncomplete',
            'reasons': ['inventoryIncomplete'],
          }),
        );
      }
      candidates.clear();
    }
    return result;
  }

  Future<RetainedCleanupOutcome> executeKubernetesDeepCleanup(
    String directory,
    Map<String, Object?> candidate,
    Future<void> Function() beforeMutation, {
    bool Function()? approvalCurrent,
  }) async {
    var submitted = false;
    var accepted = false;
    RetainedCleanupOutcome skip(String reason) =>
        (status: RetainedCleanupStatus.skipped, reason: reason);
    try {
      return await _read((session) async {
        if (session.target.id != candidate['targetId']) {
          return skip('targetChanged');
        }
        if (session is! KubernetesReleaseDeleteSession) {
          return skip('capabilityUnavailable');
        }
        Future<bool> unchanged() async {
          final current = await _inspectDeepClaims(
            session,
            directory,
            executing: true,
          );
          return current.candidates.any(
            (row) =>
                row['id'] == candidate['id'] &&
                const [
                  'targetId',
                  'namespace',
                  'namespaceUid',
                  'kind',
                  'reference',
                  'identity',
                  'resourceVersion',
                  'volumeName',
                  'volumeIdentity',
                  'volumeResourceVersion',
                  'reclaimPolicy',
                  'backingIdentity',
                  'workloadReceipts',
                ].every(
                  (key) => jsonEncode(row[key]) == jsonEncode(candidate[key]),
                ),
          );
        }

        if (!await unchanged()) return skip('protectionChanged');
        if (approvalCurrent?.call() == false) return skip('planExpired');
        await beforeMutation();
        if (!await unchanged()) return skip('protectionChanged');
        if (approvalCurrent?.call() == false) return skip('planExpired');
        submitted = true;
        await session.deleteReleaseObject(
          _deepClaimPath(candidate),
          _text(candidate['identity']),
          _text(candidate['resourceVersion']),
        );
        accepted = true;
        final outcome = await _observeDeepClaim(session, candidate);
        if (outcome['observation'] == 'absent') {
          return (
            status: RetainedCleanupStatus.deleted,
            reason: 'absenceVerified',
          );
        }
        return (
          status: RetainedCleanupStatus.pending,
          reason: switch (outcome['observation']) {
            'unavailable' => 'readbackUnavailable',
            _ when (outcome['finalizers'] as List).isNotEmpty =>
              'finalizersPending',
            _ => 'readbackPending',
          },
        );
      });
    } on GcmException catch (error) {
      if (!accepted && error.code == GcmErrorCode.permissionDenied) {
        return (
          status: RetainedCleanupStatus.failed,
          reason: 'permissionDenied',
        );
      }
      if (submitted && !accepted && error.code == GcmErrorCode.conflict) {
        return skip('identityChanged');
      }
    } on Object {
      // A transport failure after dispatch leaves a durable readback obligation.
    }
    return submitted
        ? (status: RetainedCleanupStatus.pending, reason: 'readbackUnavailable')
        : skip('protectionUnverified');
  }

  Future<Map<String, Object?>> observeKubernetesDeepCleanup(
    Map<String, Object?> candidate,
  ) async {
    try {
      return await _read((session) => _observeDeepClaim(session, candidate));
    } on Object {
      return {
        'observation': 'unavailable',
        'pvc': {'observation': 'unavailable'},
        'pv': {'observation': 'unavailable'},
        'data': {'observation': 'unknown'},
      };
    }
  }
}

Future<List<_CleanupKubeObject>> _deepList(
  KubernetesReadSession session,
  String kind,
  String collection, {
  String? namespace,
}) async {
  final rows = [
    for (final raw in await KubernetesService._list(session, collection))
      _CleanupKubeObject(kind, raw),
  ];
  final names = <(Object?, String)>{};
  final uids = <String>{};
  for (final row in rows) {
    final observedNamespace = row.metadata['namespace'];
    if ((row.raw['kind'] != null && row.raw['kind'] != kind) ||
        (namespace != null && observedNamespace != namespace) ||
        !names.add((observedNamespace, row.name)) ||
        !uids.add(row.uid)) {
      throw const FormatException();
    }
    if (kind == 'PersistentVolumeClaim' || kind == 'VolumeSnapshot') {
      KubernetesService._checkNamespaceName(_text(observedNamespace));
    } else if (namespace == null && observedNamespace != null) {
      throw const FormatException();
    }
  }
  return rows;
}

Future<List<_CleanupKubeObject>> _deepSnapshots(
  KubernetesReadSession session,
) async {
  final groups = _array((await session.get('/apis'))['groups']).map(_object);
  final group = groups
      .where((row) => _text(row['name']) == _snapshotGroup)
      .toList();
  if (group.isEmpty) return [];
  final versions = _array(group.single['versions']).map(_object);
  final snapshots = <_CleanupKubeObject>[];
  for (final version in versions) {
    final groupVersion = _text(version['groupVersion']);
    if (!RegExp(
      r'^snapshot\.storage\.k8s\.io/v[0-9]+(?:(?:alpha|beta)[0-9]+)?$',
    ).hasMatch(groupVersion)) {
      throw const FormatException();
    }
    final api = '/apis/$groupVersion';
    snapshots.addAll(
      await _deepList(session, 'VolumeSnapshot', '$api/volumesnapshots'),
    );
    snapshots.addAll(
      await _deepList(
        session,
        'VolumeSnapshotContent',
        '$api/volumesnapshotcontents',
      ),
    );
  }
  if (versions.isEmpty) throw const FormatException();
  return snapshots;
}

List<String> _deepClaimReferences(
  _CleanupKubeObject claim,
  String namespace,
  _CleanupKubeObject? volume,
  List<_CleanupKubeObject> claims,
  List<_CleanupKubeObject> workloads,
  List<_CleanupKubeObject> attachments,
) {
  bool mentionsClaim(Object? value) => switch (value) {
    Map() => value.values.any(mentionsClaim),
    List() => value.any(mentionsClaim),
    String() => value == claim.name || value == '$namespace/${claim.name}',
    _ => false,
  };
  bool clones(_CleanupKubeObject other) =>
      const ['dataSource', 'dataSourceRef'].any((key) {
        final source = _optionalObject(other.spec[key]);
        return source['kind'] == claim.kind &&
            source['name'] == claim.name &&
            (source['namespace'] ?? other.metadata['namespace']) == namespace;
      });
  return ({
    for (final row in workloads)
      if (row.owners.any((owner) => owner['uid'] == claim.uid) ||
          row.references.contains((claim.kind, claim.name)) ||
          row.kind == 'StatefulSet' &&
              row.references.any(
                (ref) =>
                    ref.$1 == 'PersistentVolumeClaimTemplate' &&
                    claim.name.startsWith('${ref.$2}-${row.name}-'),
              ) ||
          mentionsClaim(row.spec))
        row.display,
    for (final row in claims)
      if (row.uid != claim.uid &&
          (clones(row) ||
              volume != null && row.spec['volumeName'] == volume.name))
        '${row.metadata['namespace']}/${row.display}',
    if (volume != null)
      for (final row in attachments)
        if (_optionalObject(row.spec['source'])['persistentVolumeName'] ==
            volume.name)
          row.display,
  }.toList()..sort());
}

List<String> _deepSnapshotReferences(
  _CleanupKubeObject claim,
  String namespace,
  _CleanupKubeObject? volume,
  List<_CleanupKubeObject> snapshots,
) {
  final csi = _optionalObject(volume?.spec['csi']);
  return ({
    for (final row in snapshots)
      if ((row.kind == 'VolumeSnapshot' &&
              row.metadata['namespace'] == namespace &&
              row.references.contains((claim.kind, claim.name))) ||
          (row.kind == 'VolumeSnapshotContent' &&
              csi['volumeHandle'] != null &&
              row.spec['driver'] == csi['driver'] &&
              _optionalObject(row.spec['source'])['volumeHandle'] ==
                  csi['volumeHandle']))
        '${row.metadata['namespace'] ?? 'cluster'}/${row.display}',
  }.toList()..sort());
}

String? _deepBackingIdentity(_CleanupKubeObject? volume) {
  final csi = _optionalObject(volume?.spec['csi']);
  final driver = _optionalText(csi['driver']);
  final handle = _optionalText(csi['volumeHandle']);
  if (driver == null || handle == null) return null;
  return sha256.convert(utf8.encode(jsonEncode([driver, handle]))).toString();
}

Future<bool> _deepBackingVerified(
  KubernetesReadSession session,
  _CleanupKubeObject claim,
  _CleanupKubeObject volume,
  List<_CleanupKubeObject> volumes,
  String namespace,
) async {
  final csi = _optionalObject(volume.spec['csi']);
  final driver = _optionalText(csi['driver']);
  final storageClass = _optionalText(volume.spec['storageClassName']);
  final backingIdentity = _deepBackingIdentity(volume);
  final annotations = _optionalObject(claim.metadata['annotations']);
  bool singleWriter(_CleanupKubeObject object) {
    final modes = _array(object.spec['accessModes'] ?? const []);
    return modes.length == 1 &&
        const {'ReadWriteOnce', 'ReadWriteOncePod'}.contains(modes.single);
  }

  if (driver == null ||
      backingIdentity == null ||
      storageClass == null ||
      !singleWriter(claim) ||
      !singleWriter(volume) ||
      annotations['volume.kubernetes.io/storage-provisioner'] != driver ||
      _optionalObject(
            volume.metadata['annotations'],
          )['pv.kubernetes.io/provisioned-by'] !=
          driver ||
      claim.spec['storageClassName'] != storageClass ||
      claim.status['phase'] != 'Bound' ||
      volume.status['phase'] != 'Bound' ||
      volume.metadata['namespace'] != null ||
      volume.metadata['deletionTimestamp'] != null ||
      _optionalText(volume.metadata['resourceVersion']) == null ||
      volume.spec['hostPath'] != null ||
      volume.spec['local'] != null ||
      volume.spec['persistentVolumeReclaimPolicy'] != 'Retain' ||
      !_verifiedBackingVolume(claim, volumes, namespace) ||
      volumes.any(
        (row) =>
            row.uid != volume.uid &&
            _deepBackingIdentity(row) == backingIdentity,
      )) {
    return false;
  }
  final storage = await KubernetesService._getIfPresent(
    session,
    '$_storageApi/storageclasses/${Uri.encodeComponent(storageClass)}',
  );
  return _optionalObject(storage?['metadata'])['name'] == storageClass &&
      storage?['provisioner'] == driver;
}

List<String> _deepFinalizers(_CleanupKubeObject object) =>
    _array(object.metadata['finalizers'] ?? const []).map(_text).toList();

String _deepClaimPath(Map<String, Object?> candidate) {
  final namespace = _text(candidate['namespace']);
  KubernetesService._checkNamespaceName(namespace);
  if (candidate['kind'] != 'PersistentVolumeClaim') {
    throw const FormatException();
  }
  return '/api/v1/namespaces/$namespace/persistentvolumeclaims/${Uri.encodeComponent(_text(candidate['reference']))}';
}

Future<Map<String, Object?>> _observeDeepClaim(
  KubernetesReadSession session,
  Map<String, Object?> candidate,
) async {
  if (session.target.id != candidate['targetId']) throw const FormatException();
  final claimPath = _deepClaimPath(candidate);
  final namespace = _text(candidate['namespace']);
  final namespaceUid = _text(candidate['namespaceUid']);
  Future<void> verifyNamespace() async {
    final metadata = _object(
      (await session.get('/api/v1/namespaces/$namespace'))['metadata'],
    );
    if (metadata['uid'] != namespaceUid || metadata['name'] != namespace) {
      throw const FormatException();
    }
  }

  await verifyNamespace();
  final (claimReadable, claim) = await _deepReadObject(
    session,
    'PersistentVolumeClaim',
    claimPath,
  );
  final sameClaim =
      claim?.uid == candidate['identity'] &&
      claim?.name == candidate['reference'] &&
      claim?.metadata['namespace'] == namespace;
  final volumeName = _text(candidate['volumeName']);
  final (volumeReadable, volume) = await _deepReadObject(
    session,
    'PersistentVolume',
    '$_volumeCollection/${Uri.encodeComponent(volumeName)}',
  );
  final claimRef = _optionalObject(volume?.spec['claimRef']);
  final sameVolume =
      volume?.uid == candidate['volumeIdentity'] &&
      volume?.name == volumeName &&
      volume?.metadata['deletionTimestamp'] == null &&
      volume?.spec['persistentVolumeReclaimPolicy'] == 'Retain' &&
      _deepBackingIdentity(volume) == candidate['backingIdentity'] &&
      claimRef['uid'] == candidate['identity'] &&
      claimRef['namespace'] == namespace &&
      claimRef['name'] == candidate['reference'];
  final volumeRetained = sameVolume && volume?.status['phase'] == 'Released';
  await verifyNamespace();
  final observation = switch ((claim, volume)) {
    _ when !claimReadable || !volumeReadable => 'unavailable',
    (null, _) when volumeRetained => 'absent',
    (_, _)
        when (claim != null && !sameClaim) || (volume != null && !sameVolume) =>
      'identityChanged',
    (_, _) when sameClaim => 'present',
    _ => 'pending',
  };
  return {
    'observation': observation,
    'progress': claim == null && volumeRetained
        ? 'alreadyAbsent'
        : 'readbackPending',
    'finalizers': sameClaim ? _deepFinalizers(claim!) : const <String>[],
    'pvc': {
      'observation': !claimReadable
          ? 'unavailable'
          : claim == null
          ? 'absent'
          : sameClaim
          ? 'present'
          : 'changed',
      'identity': ?claim?.uid,
      'phase': ?claim?.status['phase'],
    },
    'pv': {
      'observation': !volumeReadable
          ? 'unavailable'
          : volume == null
          ? 'absent'
          : volumeRetained
          ? 'retained'
          : sameVolume
          ? 'present'
          : 'changed',
      'identity': ?volume?.uid,
      'phase': ?volume?.status['phase'],
      'reclaimPolicy': ?volume?.spec['persistentVolumeReclaimPolicy'],
    },
    'data': {'observation': 'unknown', 'reason': 'providerDataUnverified'},
  };
}

Future<(bool, _CleanupKubeObject?)> _deepReadObject(
  KubernetesReadSession session,
  String kind,
  String path,
) async {
  try {
    final raw = await KubernetesService._getIfPresent(session, path);
    return (true, raw == null ? null : _CleanupKubeObject(kind, raw));
  } on Object {
    return (false, null);
  }
}

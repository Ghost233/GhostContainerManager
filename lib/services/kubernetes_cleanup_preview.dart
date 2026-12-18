part of 'kubernetes_service.dart';

/// Observe the pinned local target without reserving or executing a plan.
Future<void> appendKubernetesCleanupPreview(
  KubernetesService service,
  DirectoryRegistry registry,
  String path,
  CleanupPreviewMode mode, {
  String? directoryIdentity,
  required List<Map<String, Object?>> retained,
  required List<Map<String, Object?>> unavailable,
  required List<Map<String, Object?>> unassociated,
}) async {
  final preview = _KubernetesCleanupPreview(
    registry,
    retained,
    unavailable,
    unassociated,
  );
  try {
    if (!path.startsWith('/')) throw KubernetesService._invalidWorkspace;
    final directoryAvailable = await Directory(path).exists();
    // The planner passes the normalized registry key for a missing directory.
    final directory = directoryAvailable
        ? await KubernetesService._canonicalWorkspace(registry, path)
        : Uri.file(path).normalizePath().toFilePath();
    final registrations = await registry.kubernetesNamespaceRegistrations(
      directory,
    );
    await service._read((session) async {
      preview.targetId = session.target.id;
      await preview.observe(
        session,
        directory,
        registrations,
        mode,
        directoryIdentity ?? await registry.directoryIdentity(directory),
        !directoryAvailable,
      );
    });
  } on GcmException catch (error) {
    preview.failure('inventory', error: error.code.name);
  } on FormatException {
    preview.failure('inventory', error: 'invalidInventory');
  } on FileSystemException {
    preview.failure('registry', error: 'registryUnavailable');
  }
}

const _cleanupCollections = [
  ('Deployment', '/apis/apps/v1', 'deployments'),
  ('ReplicaSet', '/apis/apps/v1', 'replicasets'),
  ('StatefulSet', '/apis/apps/v1', 'statefulsets'),
  ('DaemonSet', '/apis/apps/v1', 'daemonsets'),
  ('ReplicationController', '/api/v1', 'replicationcontrollers'),
  ('Job', '/apis/batch/v1', 'jobs'),
  ('CronJob', '/apis/batch/v1', 'cronjobs'),
  ('Pod', '/api/v1', 'pods'),
  ('Service', '/api/v1', 'services'),
  ('Ingress', '/apis/networking.k8s.io/v1', 'ingresses'),
  ('PersistentVolumeClaim', '/api/v1', 'persistentvolumeclaims'),
];

class _KubernetesCleanupPreview {
  _KubernetesCleanupPreview(
    this.registry,
    this.retained,
    this.unavailable,
    this.unassociated, {
    this.release,
  });

  final DirectoryRegistry registry;
  final List<Map<String, Object?>> retained;
  final List<Map<String, Object?>> unavailable;
  final List<Map<String, Object?>> unassociated;
  final _KubernetesReleaseInspection? release;
  String? targetId;

  void failure(
    String name, {
    required String error,
    String? namespace,
    String? uid,
  }) {
    unavailable.add({
      'engine': 'kubernetes',
      'kind': 'inventory',
      'reference': name,
      'identity': ?uid,
      'targetId': ?targetId,
      'namespace': ?namespace,
      'namespaceUid': ?uid,
      'reason': error,
      'reasons': [error],
      'action': 'none',
    });
  }

  Future<void> observe(
    KubernetesReadSession session,
    String directory,
    Map<String, List<String>> registrations,
    CleanupPreviewMode mode,
    String? directoryIdentity,
    bool directoryMissing,
  ) async {
    for (final entry in registrations.entries) {
      if (entry.key == session.target.id) continue;
      for (final uid in entry.value) {
        unavailable.add({
          'engine': 'kubernetes',
          'kind': 'Namespace',
          'reference': uid,
          'identity': uid,
          'targetId': entry.key,
          'ownership': 'workspace',
          'path': directory,
          'reason': 'targetChanged',
          'reasons': ['targetChanged'],
          'action': 'none',
        });
      }
    }
    final expected = (registrations[session.target.id] ?? const <String>[])
        .toSet();
    final rawNamespaces = <Map<String, dynamic>>[];
    var complete = true;
    try {
      await KubernetesService._list(
        session,
        '/api/v1/namespaces',
        observedItems: rawNamespaces,
      );
    } on GcmException catch (error) {
      failure('Namespace', error: error.code.name);
      complete = false;
    } on FormatException {
      failure('Namespace', error: 'invalidInventory');
      complete = false;
    }
    final namespaces =
        rawNamespaces
            .map((raw) => _CleanupKubeObject('Namespace', raw))
            .toList()
          ..sort((a, b) => a.name.compareTo(b.name));
    if (namespaces.map((item) => item.uid).toSet().length !=
            namespaces.length ||
        namespaces.map((item) => item.name).toSet().length !=
            namespaces.length) {
      throw const FormatException();
    }
    final groups = <JointTestGroup>[];
    final runs = await registry.kubernetesTestRuns(
      directory,
      includeHistory: true,
    );
    for (final name in await registry.kubernetesJointTestGroups()) {
      final group = await registry.kubernetesJointTestGroup(name);
      if (group == null) {
        failure('jointTestGroups', error: 'registryChanged');
      } else if (group.targetId == session.target.id) {
        groups.add(group);
      }
    }
    for (final namespace in namespaces) {
      if (!JointTestMember.isNamespaceName(namespace.name)) {
        failure('Namespace', error: 'invalidInventory', uid: namespace.uid);
        continue;
      }
      final owner = await registry.kubernetesNamespaceOwnership(
        session.target.id,
        namespace.uid,
      );
      final isSelected = expected.remove(namespace.uid);
      if (isSelected &&
          (owner.workspace != directory ||
              KubernetesService._systemNamespaces.contains(namespace.name))) {
        failure(
          'Namespace',
          error: 'namespaceOwnershipChanged',
          namespace: namespace.name,
          uid: namespace.uid,
        );
        continue;
      }
      if (isSelected) {
        await observeNamespace(
          session,
          namespace,
          directory,
          mode,
          runs,
          groups,
          await registry.kubernetesRegistrationProtection(
            session.target.id,
            namespace.uid,
            directoryIdentity,
            missing: directoryMissing,
          ),
        );
        continue;
      }
      final reason = switch (owner) {
        _ when KubernetesService._systemNamespaces.contains(namespace.name) =>
          'systemNamespace',
        (:final publicName, workspace: _) when publicName == namespace.name =>
          'publicNamespace',
        (:final workspace, publicName: _)
            when workspace != null && workspace != directory =>
          'otherDirectory',
        _ => 'unassociatedNamespace',
      };
      final row = _kubeRow(
        namespace,
        namespace,
        session.target.id,
        ownership: switch (reason) {
          'systemNamespace' => 'system',
          'publicNamespace' => 'public',
          'otherDirectory' => 'workspace',
          _ => 'unassociated',
        },
        directory: owner.workspace == directory ? null : owner.workspace,
        reasons: [reason],
        references: [
          for (final group in groups)
            if (group.members.any(
              (member) =>
                  member.namespace == namespace.name &&
                  member.namespaceUid == namespace.uid,
            ))
              'jointTest/${group.name}',
        ],
      );
      (reason == 'unassociatedNamespace' ? unassociated : retained).add(row);
    }
    for (final uid in expected.toList()..sort()) {
      failure(
        'Namespace',
        error: complete ? 'namespaceIdentityMissing' : 'inventoryIncomplete',
        uid: uid,
      );
    }
  }

  Future<void> observeNamespace(
    KubernetesReadSession session,
    _CleanupKubeObject namespace,
    String directory,
    CleanupPreviewMode mode,
    List<KubernetesTestRun> runs,
    List<JointTestGroup> groups,
    String? directoryProtection,
  ) async {
    final name = namespace.name;
    final failures = unavailable.length;
    final namespacePath = '/api/v1/namespaces/$name';
    void report(String kind, String reason) =>
        failure(kind, error: reason, namespace: name, uid: namespace.uid);
    Future<bool> sameNamespace() async {
      try {
        final current = await KubernetesService._getIfPresent(
          session,
          namespacePath,
        );
        final metadata = _optionalObject(current?['metadata']);
        final owner = await registry.kubernetesNamespaceOwnership(
          session.target.id,
          namespace.uid,
        );
        if (metadata['name'] == name &&
            metadata['uid'] == namespace.uid &&
            owner.workspace == directory &&
            owner.publicName == null) {
          return true;
        }
        report('Namespace', 'namespaceChanged');
      } on GcmException catch (error) {
        report('Namespace', error.code.name);
      } on FormatException {
        report('Namespace', 'invalidInventory');
      }
      return false;
    }

    if (!await sameNamespace()) return;

    final objects = <_CleanupKubeObject>[];
    Future<void> collect(String kind, String api) async {
      final list = <Map<String, dynamic>>[];
      try {
        await KubernetesService._list(session, api, observedItems: list);
      } on GcmException catch (error) {
        report(kind, error.code.name);
      } on FormatException {
        report(kind, 'invalidInventory');
      }
      try {
        final collection = <_CleanupKubeObject>[];
        final names = <String>{};
        final uids = <String>{};
        for (final raw in list) {
          final item = _CleanupKubeObject(kind, raw);
          if ((kind != 'PersistentVolume' &&
                  item.metadata['namespace'] != name) ||
              !names.add(item.name) ||
              !uids.add(item.uid)) {
            throw const FormatException();
          }
          collection.add(item);
        }
        objects.addAll(collection..sort((a, b) => a.name.compareTo(b.name)));
      } on FormatException {
        report(kind, 'invalidInventory');
      }
    }

    for (final (kind, api, plural) in _cleanupCollections) {
      await collect(kind, '$api/namespaces/$name/$plural');
    }
    final serviceReadiness = <String, String>{};
    for (final service in objects.where((item) => item.kind == 'Service')) {
      try {
        final endpoint = await KubernetesService._getIfPresent(
          session,
          '$namespacePath/endpoints/${service.name}',
        );
        if (endpoint == null) {
          serviceReadiness[service.uid] = 'serviceReadinessUnknown';
          continue;
        }
        final metadata = _object(endpoint['metadata']);
        if (metadata['name'] != service.name || metadata['namespace'] != name) {
          throw const FormatException();
        }
        final subsets = _array(endpoint['subsets'] ?? const []).map(_object);
        var ready = false;
        for (final subset in subsets) {
          for (final address in _array(subset['addresses'] ?? const [])) {
            _text(_object(address)['ip']);
            ready = true;
          }
        }
        if (!ready) serviceReadiness[service.uid] = 'serviceUnready';
      } on GcmException {
        serviceReadiness[service.uid] = 'serviceReadinessUnknown';
      } on FormatException {
        serviceReadiness[service.uid] = 'serviceReadinessUnknown';
      }
    }
    if (objects.any((object) => object.kind == 'PersistentVolumeClaim')) {
      await collect('PersistentVolume', '/api/v1/persistentvolumes');
    }
    if (mode == CleanupPreviewMode.deep) {
      const api = '/apis/snapshot.storage.k8s.io/v1';
      try {
        final discovery = await KubernetesService._getIfPresent(session, api);
        if (discovery != null &&
            _array(discovery['resources'])
                .any((value) => _object(value)['name'] == 'volumesnapshots')) {
          await collect(
            'VolumeSnapshot',
            '$api/namespaces/$name/volumesnapshots',
          );
        }
      } on GcmException catch (error) {
        report('VolumeSnapshot', error.code.name);
      } on FormatException {
        report('VolumeSnapshot', 'invalidInventory');
      }
    }
    if (!await sameNamespace()) return;

    retained.add(
      _kubeRow(
        namespace,
        namespace,
        session.target.id,
        ownership: 'workspace',
        directory: directory,
        reasons: [
          'namespaceProtected',
          ?directoryProtection,
          if (namespace.metadata['deletionTimestamp'] != null ||
              namespace.status['phase'] == 'Terminating')
            'namespaceTerminating',
        ],
        cascade: ['namespaceObjects'],
      ),
    );
    classify(
      session.target.id,
      namespace,
      directory,
      objects,
      runs,
      groups,
      mode,
      serviceReadiness,
    );
    await release?.considerNamespace(
      session,
      namespace,
      objects,
      runs,
      groups,
      directoryProtection ??
          (unavailable.length == failures ? null : 'inventoryIncomplete'),
      reportFailure: report,
    );
  }

  void classify(
    String target,
    _CleanupKubeObject namespace,
    String directory,
    List<_CleanupKubeObject> objects,
    List<KubernetesTestRun> runs,
    List<JointTestGroup> groups,
    CleanupPreviewMode mode,
    Map<String, String> serviceReadiness,
  ) {
    final workspaceRuns = runs
        .where(
          (run) =>
              run.targetId == target &&
              run.namespace == namespace.name &&
              run.namespaceUid == namespace.uid,
        )
        .toList();
    final knownJobs = {for (final run in workspaceRuns) ?run.jobUid: run};
    final knownPods = {
      for (final run in workspaceRuns)
        for (final uid in run.podUids?.values ?? const <String>[]) uid: run,
    };
    final latest = workspaceRuns
        .where((run) => run.executed && !run.rejected)
        .firstOrNull;
    final linked = <(String, String), Set<String>>{};
    final dependent = <String, Set<String>>{};
    final deployments = {
      for (final item in objects)
        if (item.kind == 'Deployment') item.uid: item,
    };
    for (final item in objects) {
      try {
        for (final reference in item.references) {
          linked.putIfAbsent(reference, () => {}).add(item.display);
        }
        for (final owner in item.owners) {
          dependent
              .putIfAbsent(_text(owner['uid']), () => {})
              .add(item.display);
        }
      } on FormatException {
        failure(
          item.kind,
          error: 'invalidReferences',
          namespace: namespace.name,
          uid: namespace.uid,
        );
      }
    }
    final claimUids = {
      for (final item in objects)
        if (item.kind == 'PersistentVolumeClaim') item.name: item.uid,
    };
    final boundVolumes = {
      for (final item in objects)
        if (item.kind == 'PersistentVolumeClaim')
          ?_optionalText(item.spec['volumeName']),
    };
    for (final item in objects) {
      if (item.kind == 'PersistentVolume') {
        final claim = _optionalObject(item.spec['claimRef']);
        final matchesClaim =
            claim['namespace'] == namespace.name &&
            claim['uid'] != null &&
            claim['uid'] == claimUids[claim['name']];
        if (!matchesClaim && !boundVolumes.contains(item.name)) continue;
      }
      final run = switch (item.kind) {
        'Job' when knownJobs[item.uid]?.jobName == item.name =>
          knownJobs[item.uid],
        'Pod' when knownPods[item.uid]?.podUids?[item.name] == item.uid =>
          knownPods[item.uid],
        _ => null,
      };
      final bindings = <String>{};
      if (item.kind == 'Service') {
        for (final group in groups) {
          for (final member in group.members) {
            if (member.directory == directory &&
                member.namespace == namespace.name &&
                member.service == item.name &&
                member.namespaceUid == namespace.uid) {
              bindings.add('jointTest/${group.name}');
            }
          }
        }
      }
      try {
        final consumers = linked[(item.kind, item.name)] ?? const <String>{};
        final children = dependent[item.uid] ?? const <String>{};
        final references = {
          for (final (kind, name) in item.references) '$kind/$name',
          for (final owner in item.owners)
            '${_text(owner['kind'])}/${_text(owner['name'])}',
          ...consumers,
          ...children,
          ...bindings,
        }.toList()..sort();
        final storage =
            item.kind == 'PersistentVolumeClaim' ||
            item.kind == 'PersistentVolume' ||
            item.kind == 'VolumeSnapshot';
        final stateful = item.kind == 'StatefulSet';
        final reasons = [
          if (run == null) 'objectOwnershipUnverified',
          if (storage) 'persistentData',
          if (stateful) 'statefulStorageCascadeUnverified',
          if (const {
                'Deployment',
                'ReplicaSet',
                'StatefulSet',
                'ReplicationController',
              }.contains(item.kind) &&
              item.spec['replicas'] == 0)
            'scaledZero',
          if (item.kind == 'Job') 'jobProtected',
          if (_optionalObject(item.podTemplate['spec'])['restartPolicy'] ==
              'Never')
            'restartPolicyNever',
          if (item.podContainers.any(
            (container) => container['imagePullPolicy'] == 'Never',
          ))
            'imagePullNever',
          if (item.isRollbackReplicaSet((uid) => deployments[uid]))
            'rollbackReplicaSet',
          ?serviceReadiness[item.uid],
          if (bindings.isNotEmpty) 'jointTestBinding',
          if (consumers.isNotEmpty) 'referencedByWorkload',
          if (children.isNotEmpty || item.owners.isNotEmpty)
            'controllerRelationship',
          if (run?.keep == true) 'keep',
          if (run != null && run.isActive) 'testActive',
          if (run != null && identical(run, latest)) 'latestExecutedTest',
          if (run != null && !run.executed) 'testEvidenceNotConfirmed',
          if (run != null && run.executed && !identical(run, latest))
            'testReplacementUnverified',
          if (item.metadata['deletionTimestamp'] != null) 'terminating',
          if (item.kind == 'Pod' && item.status['phase'] == 'Pending')
            'podPending',
        ];
        final row = _kubeRow(
          item,
          namespace,
          target,
          ownership: run == null ? 'unassociated' : 'workspace',
          directory: run == null ? null : directory,
          reasons: reasons,
          references: references,
          cascade: [
            ...children,
            if (stateful) 'persistentVolumeClaims',
            if (item.kind == 'PersistentVolumeClaim')
              'boundPersistentVolumeAndBackingData',
            if (item.kind == 'PersistentVolume') 'backingData',
          ],
        );
        if (storage) {
          row['reclaimPolicy'] = _optionalText(
            item.spec['persistentVolumeReclaimPolicy'],
          );
          if (mode == CleanupPreviewMode.deep) {
            row['recoverability'] = 'unverified';
          }
        }
        if (stateful) {
          final policy = _optionalObject(
            item.spec['persistentVolumeClaimRetentionPolicy'],
          );
          row['pvcRetentionPolicy'] = {
            'whenDeleted': _optionalText(policy['whenDeleted']) ?? 'Retain',
            'whenScaled': _optionalText(policy['whenScaled']) ?? 'Retain',
          };
        }
        final destination =
            run == null &&
                !storage &&
                !stateful &&
                bindings.isEmpty &&
                consumers.isEmpty
            ? unassociated
            : retained;
        destination.add(row);
      } on FormatException {
        failure(
          item.kind,
          error: 'invalidReferences',
          namespace: namespace.name,
          uid: namespace.uid,
        );
      }
    }
  }
}

Map<String, Object?> _kubeRow(
  _CleanupKubeObject item,
  _CleanupKubeObject namespace,
  String target, {
  required String ownership,
  required List<String> reasons,
  String? directory,
  List<String> references = const [],
  List<String> cascade = const [],
}) => {
  'engine': 'kubernetes',
  'kind': item.kind,
  'reference': item.name,
  'identity': item.uid,
  'targetId': target,
  'namespace': namespace.name,
  'namespaceUid': namespace.uid,
  'resourceVersion': ?_optionalText(item.metadata['resourceVersion']),
  'phase': ?_optionalText(item.status['phase']),
  if (item.spec['replicas'] case final int replicas)
    'desiredReplicas': replicas,
  'ownership': ownership,
  'path': ?directory,
  'reason': reasons.first,
  'reasons': reasons,
  'references': references,
  'action': 'none',
  'cascade': cascade,
  'dataEffect':
      cascade.any(
        (effect) =>
            effect.contains('Data') || effect == 'persistentVolumeClaims',
      )
      ? 'mayAffectPersistentData'
      : 'none',
};

Map<String, dynamic> _optionalObject(Object? value) =>
    value == null ? const {} : _object(value);

Map<String, dynamic> _sanitizeCleanupObject(
  String kind,
  Map<String, dynamic> raw,
) {
  if (kind != 'Secret') return raw;
  final rawMeta = raw['metadata'];
  final rawAnnotations = rawMeta is Map ? rawMeta['annotations'] : null;
  final hasLastApplied =
      rawAnnotations is Map &&
      rawAnnotations.containsKey(
        'kubectl.kubernetes.io/last-applied-configuration',
      );
  if (!raw.containsKey('data') &&
      !raw.containsKey('stringData') &&
      !hasLastApplied) {
    return raw;
  }
  return <String, dynamic>{
    for (final entry in raw.entries)
      if (entry.key == 'metadata' && hasLastApplied)
        'metadata': <String, dynamic>{
          for (final metaEntry in rawMeta.entries)
            if (metaEntry.key == 'annotations')
              'annotations': <String, dynamic>{
                for (final ann in rawAnnotations.entries)
                  if (ann.key !=
                          'kubectl.kubernetes.io/last-applied-configuration' &&
                      ann.key is String)
                    ann.key as String: ann.value,
              }
            else if (metaEntry.key is String)
              metaEntry.key as String: metaEntry.value,
        }
      else if (entry.key != 'data' && entry.key != 'stringData')
        entry.key: entry.value,
  };
}

class _CleanupKubeObject {
  factory _CleanupKubeObject(String kind, Map<String, dynamic> raw) =>
      _CleanupKubeObject._(kind, _sanitizeCleanupObject(kind, raw));

  _CleanupKubeObject._(this.kind, this.raw)
    : metadata = _object(raw['metadata']),
      name = _text(_object(raw['metadata'])['name']),
      uid = _text(_object(raw['metadata'])['uid']);

  final String kind;
  final Map<String, dynamic> raw;
  final Map<String, dynamic> metadata;
  final String name;
  final String uid;
  String get display => '$kind/$name';
  Map<String, dynamic> get spec => _optionalObject(raw['spec']);
  Map<String, dynamic> get status => _optionalObject(raw['status']);
  Iterable<Map<String, dynamic>> get owners =>
      _array(metadata['ownerReferences'] ?? const []).map(_object);

  Map<String, dynamic> get podTemplate => switch (kind) {
    'CronJob' => _optionalObject(
      _optionalObject(_optionalObject(spec['jobTemplate'])['spec'])['template'],
    ),
    'Pod' => raw,
    _ => _optionalObject(spec['template']),
  };

  Iterable<Map<String, dynamic>> get podContainers sync* {
    final podSpec = _optionalObject(podTemplate['spec']);
    for (final key in ['containers', 'initContainers', 'ephemeralContainers']) {
      yield* _array(podSpec[key] ?? const []).map(_object);
    }
  }

  bool isRollbackReplicaSet(
    _CleanupKubeObject? Function(String) deploymentByUid,
  ) =>
      kind == 'ReplicaSet' &&
      owners.any((owner) {
        if (owner['apiVersion'] != 'apps/v1' ||
            owner['kind'] != 'Deployment' ||
            owner['controller'] != true) {
          return false;
        }
        final deployment = deploymentByUid(_text(owner['uid']));
        if (deployment == null || deployment.name != owner['name']) {
          return false;
        }
        const revision = 'deployment.kubernetes.io/revision';
        final active = _optionalObject(
          deployment.metadata['annotations'],
        )[revision];
        return active == null ||
            _optionalObject(metadata['annotations'])[revision] != active;
      });

  Set<(String, String)> get references {
    final refs = <(String, String)>{};
    void add(String kind, Object? name) {
      if (name != null) refs.add((kind, _text(name)));
    }

    void source(String kind, Object? raw, String field) =>
        add(kind, _optionalObject(raw)[field]);
    final podSpec = _optionalObject(podTemplate['spec']);
    if (podSpec.isNotEmpty) {
      for (final container in podContainers) {
        add('Image', container['image']);
        for (final input in _array(
          container['envFrom'] ?? const [],
        ).map(_object)) {
          source('ConfigMap', input['configMapRef'], 'name');
          source('Secret', input['secretRef'], 'name');
        }
        for (final env in _array(container['env'] ?? const []).map(_object)) {
          final from = _optionalObject(env['valueFrom']);
          source('ConfigMap', from['configMapKeyRef'], 'name');
          source('Secret', from['secretKeyRef'], 'name');
        }
      }
      for (final volume in _array(
        podSpec['volumes'] ?? const [],
      ).map(_object)) {
        source(
          'PersistentVolumeClaim',
          volume['persistentVolumeClaim'],
          'claimName',
        );
        source('HostPath', volume['hostPath'], 'path');
        source('ConfigMap', volume['configMap'], 'name');
        source('Secret', volume['secret'], 'secretName');
        final projection = _optionalObject(volume['projected']);
        for (final item in _array(
          projection['sources'] ?? const [],
        ).map(_object)) {
          source('ConfigMap', item['configMap'], 'name');
          source('Secret', item['secret'], 'name');
        }
      }
      for (final secret in _array(podSpec['imagePullSecrets'] ?? const [])) {
        source('Secret', secret, 'name');
      }
    }
    if (kind == 'StatefulSet') {
      add('Service', spec['serviceName']);
      for (final claim in _array(
        spec['volumeClaimTemplates'] ?? const [],
      ).map(_object)) {
        source('PersistentVolumeClaimTemplate', claim['metadata'], 'name');
      }
    }
    if (kind == 'PersistentVolumeClaim') {
      add('PersistentVolume', spec['volumeName']);
      for (final key in ['dataSource', 'dataSourceRef']) {
        final from = _optionalObject(spec[key]);
        if (from['kind'] case final String sourceKind) {
          final sourceNamespace = _optionalText(from['namespace']);
          add(
            sourceNamespace == null
                ? sourceKind
                : '$sourceNamespace/$sourceKind',
            from['name'],
          );
        }
      }
    }
    if (kind == 'PersistentVolume') {
      final claim = _optionalObject(spec['claimRef']);
      // A cluster-scoped claim reference can point outside the selected namespace.
      final claimNamespace = _optionalText(claim['namespace']);
      add(
        'PersistentVolumeClaim',
        claimNamespace == null || claim['name'] == null
            ? null
            : '$claimNamespace/${_text(claim['name'])}',
      );
      source('HostPath', spec['hostPath'], 'path');
      source('LocalPath', spec['local'], 'path');
    }
    if (kind == 'VolumeSnapshot') {
      final from = _optionalObject(spec['source']);
      add('PersistentVolumeClaim', from['persistentVolumeClaimName']);
      add(
        'VolumeSnapshotContent',
        _optionalObject(status)['boundVolumeSnapshotContentName'] ??
            from['volumeSnapshotContentName'],
      );
    }
    if (kind == 'Ingress') {
      void backend(Object? raw) =>
          source('Service', _optionalObject(raw)['service'], 'name');
      backend(spec['defaultBackend']);
      for (final rule in _array(spec['rules'] ?? const []).map(_object)) {
        final http = _optionalObject(rule['http']);
        for (final path in _array(http['paths'] ?? const []).map(_object)) {
          backend(path['backend']);
        }
      }
      for (final tls in _array(spec['tls'] ?? const []).map(_object)) {
        add('Secret', tls['secretName']);
      }
    }
    if (kind == 'HorizontalPodAutoscaler') {
      final target = _optionalObject(spec['scaleTargetRef']);
      if (target['kind'] case final String targetKind) {
        add(targetKind, target['name']);
      }
    }
    if (kind == 'ServiceAccount') {
      for (final secret in _array(raw['secrets'] ?? const [])) {
        source('Secret', secret, 'name');
      }
      for (final secret in _array(raw['imagePullSecrets'] ?? const [])) {
        source('Secret', secret, 'name');
      }
    }
    return refs;
  }
}

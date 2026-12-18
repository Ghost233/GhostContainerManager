part of 'kubernetes_service.dart';

/// A fresh inventory from one verified local target. Its result only describes
/// Kubernetes references. Callers still check ownership, replacement and policy.
class KubernetesImageReferences {
  KubernetesImageReferences._(
    this._references,
    this.complete, {
    this.configured = true,
  });

  final List<_KubernetesImageReference> _references;
  final bool complete;
  final bool configured;

  ({List<String> reasons, List<String> references}) protectionFor(
    String imageId, {
    required Iterable<String> knownReferences,
    Set<String> verifiedLocalDigests = const {},
  }) {
    final aliases = {
      for (final image in knownReferences) _kubeImageName(image),
    };
    final repositories = {
      for (final alias in aliases)
        if (!isFullImageId(alias)) _kubeImageRepository(alias),
    };
    final digests = {
      imageId,
      for (final alias in aliases) ?_imageDigest(alias),
    };
    final reasons = <String>{
      if (!complete) 'kubernetesImageInventoryIncomplete',
    };
    final consumers = <String>{};
    for (final reference in _references) {
      final image = _kubeImageName(reference.image);
      final digest = _imageDigest(image);
      final ambiguous = digest == null
          ? const {
              'kubernetesNeverImage',
              'kubernetesRollbackImage',
            }.contains(reference.reason)
          : !verifiedLocalDigests.contains(digest);
      if (digests.contains(digest) || aliases.contains(image)) {
        reasons.add(reference.reason);
        consumers.add(reference.object);
      } else if (ambiguous &&
          (reference.repository == null ||
              repositories.contains(reference.repository))) {
        // An unknown manifest, rollback tag or locally cached Never tag can
        // still identify this image even if Docker currently resolves another ID.
        reasons.add('kubernetesImageIdentityUnverified');
        consumers.add(reference.object);
      }
    }
    return (
      reasons: reasons.toList()..sort(),
      references: consumers.toList()..sort(),
    );
  }
}

typedef _KubernetesImageReference = ({
  String image,
  String object,
  String reason,
  String? repository,
});

String? _imageDigest(String image) {
  final digest = image.split('@').last;
  return isFullImageId(digest) ? digest : null;
}

String _kubeImageName(String value) {
  final raw = value.contains('://') ? value.split('://').last : value;
  if (isFullImageId(raw)) return raw;
  final pieces = raw.split('@');
  final parsed = splitImageReference(pieces.first);
  final slash = parsed.name.indexOf('/');
  final host = slash < 0 ? '' : parsed.name.substring(0, slash);
  final String name;
  if (slash < 0) {
    name = 'docker.io/library/${parsed.name}';
  } else if (!host.contains('.') &&
      !host.contains(':') &&
      host != 'localhost') {
    name = 'docker.io/${parsed.name}';
  } else if (host == 'docker.io' || host == 'index.docker.io') {
    final repository = parsed.name.substring(slash + 1);
    name =
        'docker.io/${repository.contains('/') ? repository : 'library/$repository'}';
  } else {
    name = parsed.name;
  }
  return pieces.length == 1
      ? '$name:${parsed.tag ?? 'latest'}'
      : '$name@${pieces.last}';
}

String _kubeImageRepository(String name) =>
    name.contains('@') ? name.split('@').first : splitImageReference(name).name;

extension KubernetesImageReferenceInventory on KubernetesService {
  Future<KubernetesImageReferences> readImageReferences({
    String? expectedTargetId,
    KubernetesReadSession? session,
    DirectoryRegistry? registry,
  }) async {
    Future<KubernetesImageReferences> run(KubernetesReadSession active) async {
      if (expectedTargetId != null && active.target.id != expectedTargetId) {
        throw KubernetesService._targetChanged;
      }
      var complete = true;
      final references = <_KubernetesImageReference>[];
      Future<List<_CleanupKubeObject>> collect(String kind, String path) async {
        final raw = <Map<String, dynamic>>[];
        try {
          await KubernetesService._list(active, path, observedItems: raw);
        } on GcmException {
          complete = false;
        } on FormatException {
          complete = false;
        }
        final objects = <_CleanupKubeObject>[];
        final uids = <String>{};
        for (final row in raw) {
          try {
            final item = _CleanupKubeObject(kind, row);
            if (!uids.add(item.uid)) throw const FormatException();
            objects.add(item);
          } on FormatException {
            complete = false;
          }
        }
        return objects;
      }

      Future<Map<String, String>> namespaces() async {
        final objects = await collect('Namespace', '/api/v1/namespaces');
        final byName = {for (final item in objects) item.name: item.uid};
        if (byName.length != objects.length) complete = false;
        return byName;
      }

      final before = await namespaces();
      final deployments = <(String, String), _CleanupKubeObject>{};
      for (final (kind, api, plural) in _cleanupCollections) {
        if (!_imageWorkloadKinds.contains(kind)) continue;
        for (final item in await collect(kind, '$api/$plural')) {
          try {
            final namespace = _text(item.metadata['namespace']);
            if (!before.containsKey(namespace)) throw const FormatException();
            if (kind == 'Deployment') deployments[(namespace, item.uid)] = item;
            final rollback = item.isRollbackReplicaSet(
              (uid) => deployments[(namespace, uid)],
            );
            final object = '$namespace/${item.display}';
            final podSpec = _object(item.podTemplate['spec']);
            if (_array(podSpec['containers']).isEmpty) complete = false;
            final podImages = <String, String>{};
            for (final container in item.podContainers) {
              final image = _text(container['image']);
              final canonical = _kubeImageName(image);
              final repository = isFullImageId(canonical)
                  ? null
                  : _kubeImageRepository(canonical);
              if (container['name'] case final String name
                  when repository != null) {
                podImages[name] = repository;
              }
              references.add((
                image: image,
                object: object,
                reason: 'kubernetesTemplateImage',
                repository: repository,
              ));
              if (rollback) {
                references.add((
                  image: image,
                  object: object,
                  reason: 'kubernetesRollbackImage',
                  repository: repository,
                ));
              }
              if (container['imagePullPolicy'] == 'Never') {
                references.add((
                  image: image,
                  object: object,
                  reason: 'kubernetesNeverImage',
                  repository: repository,
                ));
              }
            }
            if (kind != 'Pod') continue;
            for (final key in [
              'containerStatuses',
              'initContainerStatuses',
              'ephemeralContainerStatuses',
            ]) {
              for (final raw in _array(item.status[key] ?? const [])) {
                final status = _object(raw);
                final id = status['imageID'];
                if (id == null || id == '') continue;
                final image = _text(id);
                final named = _kubeImageName(image);
                if (_imageDigest(named) == null) complete = false;
                references.add((
                  image: image,
                  object: object,
                  reason: 'kubernetesPodImageId',
                  repository: named.contains('@')
                      ? _kubeImageRepository(named)
                      : podImages[status['name']],
                ));
              }
            }
          } on FormatException {
            complete = false;
          }
        }
      }
      final after = await namespaces();
      if (before.length != after.length ||
          before.entries.any((entry) => after[entry.key] != entry.value)) {
        complete = false;
      }
      return KubernetesImageReferences._(references, complete);
    }

    if (session != null) return run(session);
    try {
      return await _read(run);
    } on LocalKubernetesUnconfiguredException {
      final registries = {?directoryRegistry, ?registry};
      if (expectedTargetId != null || registries.isEmpty) rethrow;
      try {
        for (final entry in registries) {
          if (await entry.hasRegisteredKubernetesNamespaces()) rethrow;
        }
      } on Object {
        rethrow;
      }
      return KubernetesImageReferences._(const [], true, configured: false);
    }
  }
}

const _imageWorkloadKinds = {
  'Deployment',
  'ReplicaSet',
  'StatefulSet',
  'DaemonSet',
  'ReplicationController',
  'Job',
  'CronJob',
  'Pod',
};

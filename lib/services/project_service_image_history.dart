part of 'project_service.dart';

extension ProjectServiceImageHistory on ProjectService {
  /// Maps a native image or manifest digest without consulting mutable tags.
  Future<String?> resolveKubernetesImageDigest(String digest) async {
    if (!isFullImageId(digest)) return null;
    final candidates = <String>{};
    for (final image in await _imageService.listImages()) {
      final id = image.digest;
      if (id == null || !isFullImageId(id)) return null;
      if (id == digest ||
          image.repoDigests.any((alias) => alias.split('@').last == digest)) {
        candidates.add(id);
      }
    }
    return candidates.singleOrNull;
  }

  /// Pairs a native Pod image ID with two builds registered for this directory.
  Future<({ImageHistoryReplacement replacement, String currentImageId})?>
  kubernetesBuildReplacement({
    required String path,
    required String directoryIdentity,
    required String previousImageId,
    required String previousReference,
    required String currentReference,
  }) async => previousReference == currentReference
      ? null
      : _registeredBuildReplacement(
          path: path,
          directoryIdentity: directoryIdentity,
          previousImageId: previousImageId,
          currentReference: currentReference,
          rollbackReference: previousReference,
        );

  /// Resolves immutable runtime identities to the IDs returned by project_build.
  Future<({ImageHistoryReplacement replacement, String currentImageId})?>
  composeBuildReplacement({
    required String path,
    required String directoryIdentity,
    required String previousImageId,
    required String currentReference,
  }) => _registeredBuildReplacement(
    path: path,
    directoryIdentity: directoryIdentity,
    previousImageId: previousImageId,
    currentReference: currentReference,
  );

  Future<({ImageHistoryReplacement replacement, String currentImageId})?>
  _registeredBuildReplacement({
    required String path,
    required String directoryIdentity,
    required String previousImageId,
    required String currentReference,
    String? rollbackReference,
  }) async {
    final scope = await _cleanupScope(path);
    final project = scope.project;
    if (project == null ||
        await directoryRegistry.directoryIdentity(scope.path) !=
            directoryIdentity) {
      return null;
    }
    final currentImageId = await _imageIdBeforeBuild(currentReference);
    if (currentImageId == null ||
        currentImageId == previousImageId ||
        await _imageIdBeforeBuild(previousImageId) != previousImageId ||
        (rollbackReference != null &&
            await _imageIdBeforeBuild(rollbackReference) != previousImageId)) {
      return null;
    }
    final rows = (await _cleanup.resources(project)).where(
      (row) =>
          row['kind'] == 'image' &&
          row['buildPath'] == scope.path &&
          row['buildDirectoryIdentity'] == directoryIdentity,
    );
    final rowList = rows.toList(growable: false);
    final byId = {
      for (final row in rowList)
        if (row['id'] is String) row['id']! as String: row,
    };
    final oldReference = rollbackReference ?? currentReference;
    final old = rowList
        .where(
          (row) =>
              row['reference'] == oldReference &&
              row['identity'] == previousImageId,
        )
        .lastOrNull;
    final current = rowList
        .where(
          (row) =>
              row['reference'] == currentReference &&
              row['identity'] == currentImageId,
        )
        .lastOrNull;
    if (old == null || current == null) return null;
    if (rollbackReference == null &&
        !_hasBuildPredecessor(
          current['buildPredecessor'] as String?,
          old['id']! as String,
          byId,
        )) {
      return null;
    }
    return (
      replacement: ImageHistoryReplacement(
        path: scope.path,
        previousResourceId: old['id']! as String,
        currentResourceId: current['id']! as String,
      ),
      currentImageId: currentImageId,
    );
  }

  static bool _hasBuildPredecessor(
    String? startId,
    String targetId,
    Map<String, Map<String, Object?>> byId,
  ) {
    final visited = <String>{};
    var cursor = startId;
    while (cursor != null && visited.add(cursor)) {
      if (cursor == targetId) return true;
      cursor = byId[cursor]?['buildPredecessor'] as String?;
    }
    return false;
  }

  /// Only internal rollout code supplies replacement and static-reference proof.
  Future<List<Map<String, Object?>>> reclaimImageHistory({
    required Iterable<ImageHistoryReplacement> replacements,
    required ReadImageHistoryReplacement readReplacement,
    required Future<KubernetesImageReferences> Function() readKubernetesImages,
    bool requireKubernetes = true,
  }) async {
    final selected = await Future.wait(
      replacements.map((replacement) async {
        try {
          final scope = await _cleanupScope(replacement.path);
          final policy = await directoryRegistry.cleanupPolicy(scope.path);
          return (
            replacement: replacement,
            project: scope.project,
            policy: policy,
          );
        } on Object {
          return (replacement: replacement, project: null, policy: null);
        }
      }),
    );
    return [
      for (final (:replacement, :project, :policy) in selected)
        if (project == null || policy == null)
          {
            'path': replacement.path,
            'id': replacement.previousResourceId,
            'result': 'retained',
            'reason': 'directoryOwnershipUnverified',
          }
        else
          await _cleanup.reclaimImageHistory(
            directoryRegistry,
            policy,
            project,
            replacement,
            readReplacement,
            readKubernetesImages,
            requireKubernetes: requireKubernetes,
          ),
    ];
  }
}

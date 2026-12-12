part of 'project_service.dart';

extension ProjectServiceImageHistory on ProjectService {
  /// Resolves immutable runtime identities to the IDs returned by project_build.
  Future<({ImageHistoryReplacement replacement, String currentImageId})?>
  composeBuildReplacement({
    required String path,
    required String directoryIdentity,
    required String previousImageId,
    required String currentReference,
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
        await _imageIdBeforeBuild(previousImageId) != previousImageId) {
      return null;
    }
    final rows = (await _cleanup.resources(project)).where(
      (row) =>
          row['kind'] == 'image' &&
          row['buildPath'] == scope.path &&
          row['buildDirectoryIdentity'] == directoryIdentity &&
          row['reference'] == currentReference,
    );
    final old = rows.where((row) => row['identity'] == previousImageId);
    final current = rows.where((row) => row['identity'] == currentImageId);
    if (old.length != 1 ||
        current.length != 1 ||
        current.single['buildPredecessor'] != old.single['id']) {
      return null;
    }
    return (
      replacement: ImageHistoryReplacement(
        path: scope.path,
        previousResourceId: old.single['id']! as String,
        currentResourceId: current.single['id']! as String,
      ),
      currentImageId: currentImageId,
    );
  }

  /// Only internal rollout code supplies replacement and static-reference proof.
  Future<List<Map<String, Object?>>> reclaimImageHistory({
    required Iterable<ImageHistoryReplacement> replacements,
    required ReadImageHistoryReplacement readReplacement,
    required Future<KubernetesImageReferences> Function() readKubernetesImages,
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
          ),
    ];
  }
}

part of 'project_service.dart';

extension ProjectServiceImageHistory on ProjectService {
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

part of 'project_cleanup.dart';

/// IDs returned by the GCM build registration, paired by the rollout owner.
class ImageHistoryReplacement {
  const ImageHistoryReplacement({
    required this.path,
    required this.previousResourceId,
    required this.currentResourceId,
  });

  final String path;
  final String previousResourceId;
  final String currentResourceId;
}

typedef ImageHistoryTransition = ({
  String path,
  String previousImageId,
  String currentImageId,
  String previousReference,
  String currentReference,
  Set<String> previousAliases,
});

/// Reads verified same-role takeover and drain, and checks all static Compose
/// definitions and rollback requirements that could refer to the old image.
/// Null means evidence is incomplete. A nonempty list identifies protections.
typedef ReadImageHistoryReplacement = Future<List<String>?> Function(
  ImageHistoryTransition transition,
);

extension ProjectImageHistory on ProjectCleanup {
  Future<List<Map<String, Object?>>> startupImageHistory(
    DirectoryRegistry registry,
  ) async {
    final resources = await _serial(_all);
    final byId = {for (final row in resources) row.id: row};
    final policies = <String, DirectoryCleanupPolicy?>{};
    final reported = <String>{};
    final rows = <Map<String, Object?>>[];
    for (final successor in resources) {
      final previous = byId[successor.data['buildPredecessor']];
      final path = successor.data['buildPath'];
      if (previous == null ||
          path is! String ||
          previous.data['buildPath'] != path ||
          !reported.add(previous.id)) {
        continue;
      }
      if (!policies.containsKey(path)) {
        try {
          policies[path] = await registry.cleanupPolicy(path);
        } on Object {
          policies[path] = null;
        }
      }
      final policy = policies[path];
      rows.add({
        'kind': 'imageHistory',
        'path': path,
        'id': previous.id,
        'identity': previous.identity,
        'reference': previous.reference,
        'status': 'retained',
        'reason': switch (policy) {
          null => 'directoryOwnershipUnverified',
          _
              when policy.directoryIdentity !=
                      previous.data['buildDirectoryIdentity'] ||
                  policy.directoryIdentity !=
                      successor.data['buildDirectoryIdentity'] =>
            'directoryOwnershipUnverified',
          _ when !policy.imageHistoryEnabled => 'imageHistoryDisabled',
          _ => 'replacementUnverified',
        },
      });
    }
    return rows;
  }

  Future<Map<String, Object?>> reclaimImageHistory(
    DirectoryRegistry registry,
    DirectoryCleanupPolicy policy,
    String project,
    ImageHistoryReplacement replacement,
    ReadImageHistoryReplacement readReplacement,
    Future<KubernetesImageReferences> Function() readKubernetesImages,
  ) => _images.serializeImageRetention(() async {
    Map<String, Object?> outcome(
      String reason, {
      String result = 'retained',
      _Resource? previous,
      List<String> references = const [],
    }) => {
      'path': policy.path,
      'id': replacement.previousResourceId,
      'identity': ?previous?.identity,
      'reference': ?previous?.reference,
      'reason': reason,
      'result': result,
      'references': references,
    };
    _Resource? knownPrevious;
    try {
      final records = await _all();
      bool owned(_Resource row) =>
          row.kind == 'image' &&
          row.project == project &&
          row.data['buildPath'] == policy.path &&
          row.data['buildDirectoryIdentity'] == policy.directoryIdentity;
      final previous = records
          .where(
            (row) => row.id == replacement.previousResourceId && owned(row),
          )
          .firstOrNull;
      final current = records
          .where((row) => row.id == replacement.currentResourceId && owned(row))
          .firstOrNull;
      if (previous == null) return outcome('buildOwnershipUnverified');
      knownPrevious = previous;
      final pending = await _images.readPendingHistoryDeletion(
        path: policy.path,
        tag: previous.reference,
        imageId: previous.identity,
      );
      if (pending != null) {
        return outcome(
          pending.reason,
          result: pending.result.name,
          previous: previous,
        );
      }
      if (current == null || previous.identity == current.identity) {
        return outcome('buildOwnershipUnverified', previous: previous);
      }
      final sameTag = previous.reference == current.reference;
      if (sameTag && current.data['buildPredecessor'] != previous.id) {
        return outcome('buildPredecessorUnverified', previous: previous);
      }
      if (!policy.imageHistoryEnabled) {
        return outcome('imageHistoryDisabled', previous: previous);
      }
      if (ProjectCleanup._keepsImage(records, previous.identity)) {
        return outcome('keep', previous: previous);
      }
      if (records.any(
        (row) =>
            row.id != previous.id &&
            ((row.kind == 'image' && row.identity == previous.identity) ||
                row.links('dependsOn').contains(previous.id)),
      )) {
        return outcome('projectReference', previous: previous);
      }
      final containers = await _containers.readRuntimeContainers();
      final uses = <String>[];
      for (final container in containers) {
        final raw = container.rawConfiguration['docker'];
        final imageId = raw is Map ? raw['Image'] : null;
        final id = container.dockerId;
        if (id == null || imageId is! String || !isFullImageId(imageId)) {
          return outcome('inventoryIncomplete', previous: previous);
        }
        if (imageId == previous.identity) uses.add(id);
      }
      if (uses.isNotEmpty) {
        return outcome(
          'containerReference',
          previous: previous,
          references: uses,
        );
      }
      final images = await _images.listImages();
      final digests = <String>{};
      for (final image in images) {
        final id = image.digest;
        if (id == null || !isFullImageId(id) || image.reference.isEmpty) {
          return outcome('inventoryIncomplete', previous: previous);
        }
        digests.add(id);
        for (final reference in image.repoDigests) {
          final digest = reference.split('@').last;
          if (!isFullImageId(digest)) {
            return outcome('inventoryIncomplete', previous: previous);
          }
          digests.add(digest);
        }
      }
      final live = await _images.inspect(current.reference);
      if (_images.requireImageId(live) != current.identity ||
          live.labels[_projectLabel] != project) {
        return outcome('identityChanged', previous: previous);
      }
      final old = images.where((image) => image.digest == previous.identity);
      if (old.isEmpty) {
        // Confirm a fresh immutable-ID read before reporting absence.
        try {
          await _images.inspect(previous.identity);
          return outcome('inventoryIncomplete', previous: previous);
        } on GcmException catch (error) {
          if (error.code != GcmErrorCode.notFound) rethrow;
          return outcome(
            'alreadyAbsent',
            result: 'alreadyAbsent',
            previous: previous,
          );
        }
      }
      final aliases = {
        for (final image in old)
          if (image.reference != previous.identity) image.reference,
        for (final image in old) ...image.repoDigests,
      };
      final oldTag = aliases.contains(previous.reference);
      if (sameTag && oldTag ||
          !sameTag &&
              images.any(
                (row) =>
                    row.reference == previous.reference &&
                    row.digest != previous.identity,
              )) {
        return outcome('identityChanged', previous: previous);
      }
      if (!oldTag && aliases.isNotEmpty) {
        return outcome(
          'imageAlias',
          previous: previous,
          references: aliases.toList()..sort(),
        );
      }
      final transition = (
        path: policy.path,
        previousImageId: previous.identity,
        currentImageId: current.identity,
        previousReference: previous.reference,
        currentReference: current.reference,
        previousAliases: Set.unmodifiable(aliases),
      );
      final staticReferences = await readReplacement(transition);
      if (staticReferences == null) {
        return outcome('replacementUnverified', previous: previous);
      }
      if (staticReferences.isNotEmpty) {
        return outcome(
          'staticReference',
          previous: previous,
          references: staticReferences,
        );
      }
      final kube = await readKubernetesImages();
      final protection = kube.protectionFor(
        previous.identity,
        knownReferences: {previous.reference, ...aliases},
        verifiedLocalDigests: digests,
      );
      if (protection.reasons.isNotEmpty) {
        return outcome(
          protection.reasons.first,
          previous: previous,
          references: protection.references,
        );
      }
      final (:result, :reason) = await _images.deleteVerifiedHistory(
        path: policy.path,
        project: project,
        reference: oldTag ? previous.reference : previous.identity,
        imageId: previous.identity,
        verifyBeforeSubmit: () async {
          final references = await readReplacement(transition);
          if (references == null) {
            throw const ImageDeletionBlocked(
              'replacementUnverified',
              '提交前无法重新核实换版与静态引用。',
            );
          }
          if (references.isNotEmpty) {
            throw const ImageDeletionBlocked(
              'staticReference',
              '提交前检测到新的静态引用。',
            );
          }
          final currentKubernetes = await readKubernetesImages();
          final currentProtection = currentKubernetes.protectionFor(
            previous.identity,
            knownReferences: {previous.reference, ...aliases},
            verifiedLocalDigests: digests,
          );
          if (currentProtection.reasons.isNotEmpty) {
            throw ImageDeletionBlocked(
              currentProtection.reasons.first,
              '提交前检测到 Kubernetes 镜像保护。',
            );
          }
          final latest = await _images.inspect(current.reference);
          if (_images.requireImageId(latest) != current.identity ||
              latest.labels[_projectLabel] != project) {
            throw const ImageDeletionBlocked('identityChanged', '替代镜像发生变化。');
          }
          final now = await _images.listImages();
          final currentAliases = {
            for (final image in now.where(
              (row) => row.digest == previous.identity,
            )) ...[
              if (image.reference != previous.identity) image.reference,
              ...image.repoDigests,
            ],
          };
          if (currentAliases.length != aliases.length ||
              !currentAliases.containsAll(aliases)) {
            throw const ImageDeletionBlocked('identityChanged', '旧镜像的引用发生变化。');
          }
        },
        authorizeSubmission: (submit) =>
            registry.submitImageHistoryDeletion(policy, submit),
      );
      return outcome(reason, result: result.name, previous: previous);
    } on ImageDeletionBlocked catch (error) {
      return outcome(error.reason, previous: knownPrevious);
    } on GcmException catch (error) {
      return outcome(error.code.wireName, previous: knownPrevious);
    } on Object {
      return outcome('evidenceUnavailable', previous: knownPrevious);
    }
  });
}

/// Shared fail-closed protection guards for destructive Docker operations.
///
/// Used by both `GhostContainerManagerApp` (desktop UI) and
/// `buildBusinessToolRegistry` (MCP entry point, including headless tests) so
/// every destructive prune/delete path enforces the same invariants.
library;

import 'container_service.dart';
import 'errors.dart';
import 'image_service.dart';
import 'kubernetes_service.dart';
import 'mount_service.dart';
import 'network_service.dart';
import 'project_service.dart';
import 'resource_protection.dart';

typedef SystemPruneGuard = Future<void> Function({
  required bool all,
  required bool volumes,
});

/// Wraps [ProjectService.readResourceProtection] to fail closed when the
/// Docker engine identity cannot be verified (instead of treating an empty map
/// as "nothing is protected").
ReadResourceProtection buildFailClosedProtectionReader({
  required ContainerService Function() containerService,
  required ProjectService Function() projectService,
  KubernetesService? Function()? kubernetesService,
}) =>
    (kind) => projectService().readResourceProtection(
      kind,
      kubernetes: kubernetesService?.call(),
      failClosed: true,
    );

/// Returns all full Docker container IDs registered to any management
/// directory.
Future<Set<String>> Function() buildProtectedContainerIdsReader(
  ProjectService Function() projectService,
) =>
    () async => (await projectService().directoryRegistry.containerOwners())
        .keys
        .toSet();

/// Composes stopped-container, network, image, and optional volume prune
/// guards for `SystemService.pruneSystem`.
SystemPruneGuard buildSystemPruneGuard({
  required ContainerService Function() containerService,
  ImageService? Function()? imageService,
  MountService? Function()? mountService,
  NetworkService? Function()? networkService,
  ReadResourceProtection? readProtection,
  Future<Set<String>> Function()? readProtectedContainerIds,
}) => ({required bool all, required bool volumes}) async {
  final prunedContainerIds = await containerService().ensurePruneStoppedAllowed(
    readProtectedContainerIds: readProtectedContainerIds,
  );
  final networks = networkService?.call();
  if (networks != null) {
    await networks.ensurePruneNetworksAllowed(
      readProtection: readProtection,
      ignoreContainerIds: prunedContainerIds,
    );
  } else if (readProtection != null) {
    throw const GcmException(
      GcmErrorCode.conflict,
      'Unable to verify network protection without NetworkService; refusing system prune.',
    );
  }
  final images = imageService?.call();
  if (images != null) {
    await images.ensurePruneImagesAllowed(
      all: all,
      readProtection: readProtection,
      // `docker system prune -a` deletes newly-stopped containers before
      // pruning images, so do not skip running-container images across that
      // TOCTOU window.
      skipRunning: false,
    );
  } else if (readProtection != null) {
    throw const GcmException(
      GcmErrorCode.conflict,
      'Unable to verify image protection without ImageService; refusing system prune.',
    );
  }
  if (volumes) {
    final mounts = mountService?.call();
    if (mounts != null) {
      await mounts.ensurePruneVolumesAllowed(
        all: false,
        readProtection: readProtection,
        ignoreContainerIds: prunedContainerIds,
      );
    } else if (readProtection != null) {
      throw const GcmException(
        GcmErrorCode.conflict,
        'Unable to verify volume protection without MountService; refusing system prune with volumes.',
      );
    }
  }
};

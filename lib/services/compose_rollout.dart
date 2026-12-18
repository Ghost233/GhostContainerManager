part of 'compose_service.dart';

const _rolloutUrl = 'io.ghost233.gcm.rollout.url';
const _rollbackImage = 'io.ghost233.gcm.rollout.rollback-image';
const _configHash = 'com.docker.compose.config-hash';
const _configFiles = 'com.docker.compose.project.config_files';
const _environmentFiles = 'com.docker.compose.project.environment_file';

typedef _RouteResponse = ({String containerId, Set<String> drained});

extension ComposeImageReferenceInventory on ComposeService {
  Future<List<String>?> readStaticImageReferences(
    ImageHistoryTransition transition,
  ) => _registeredComposeImageReferences(transition);

  Future<List<String>?> readStaticNetworkReferences(
    String path,
    String project,
    String network,
  ) => _registeredComposeReferences((owner, config) {
    final definitions = config['networks'];
    if (definitions == null) return const [];
    if (definitions is! Map) return null;
    final uses = <String>[];
    for (final entry in definitions.entries) {
      final definition = entry.value;
      if (definition is! Map || definition['name'] is! String) return null;
      if (definition['name'] == network &&
          (owner != path ||
              config['name'] != project ||
              definition['external'] == true)) {
        uses.add('${entry.key}');
      }
    }
    return uses;
  });

  Future<List<String>?> readStaticVolumeReferences(
    String path,
    String project,
    String role,
    String volume,
  ) => _registeredComposeReferences((owner, config) {
    final definitions = config['volumes'];
    if (definitions == null) return const [];
    if (definitions is! Map) return null;
    final uses = <String>[];
    for (final entry in definitions.entries) {
      final definition = entry.value;
      if (definition is! Map || definition['name'] is! String) return null;
      if (definition['name'] == volume &&
          (owner != path ||
              config['name'] != project ||
              entry.key != role ||
              !_managedVolumeDefinition(definition, volume))) {
        uses.add('${entry.key}');
      }
    }
    return uses;
  }, distinguishDirectory: true);

  Future<bool> verifyWorkspaceVolumeSource(
    String path,
    ComposeProjectInput source,
    String service,
    String role,
    String volume,
    String destination,
  ) async {
    final config = await _trustedVolumeConfig(path, source);
    return config != null &&
        config['name'] == source.projectName &&
        _managedVolumeMount(config, service, role, volume, destination);
  }
}

bool _managedVolumeDefinition(Object? definition, String volume) =>
    definition is Map &&
    definition['name'] == volume &&
    (!definition.containsKey('external') || definition['external'] == false) &&
    (!definition.containsKey('driver') || definition['driver'] == 'local') &&
    (!definition.containsKey('driver_opts') ||
        (definition['driver_opts'] is Map &&
            (definition['driver_opts'] as Map).isEmpty));

bool _managedVolumeMount(
  Map<String, Object?> config,
  String service,
  String role,
  String volume,
  String destination,
) {
  final definitions = config['volumes'];
  final services = config['services'];
  final spec = services is Map ? services[service] : null;
  final mounts = spec is Map ? spec['volumes'] : null;
  return definitions is Map &&
      _managedVolumeDefinition(definitions[role], volume) &&
      mounts is List &&
      mounts.any(
        (mount) =>
            mount is Map &&
            mount['type'] == 'volume' &&
            mount['source'] == role &&
            mount['target'] == destination,
      );
}

extension _ComposeRollout on ComposeService {
  Future<ComposeRunResult> _protectedRollout(
    ComposeProjectInput input,
    _ManagedComposeProject scope,
    List<String> command,
    String service,
  ) async {
    final projects = projectService;
    final kube = kubernetes;
    final old = _role(scope.containers, service).singleOrNull;
    final oldImage = old == null ? null : _nativeImage(old);
    final oldId = old?.dockerId;
    final oldRoute = _localRoute(old?.labels[_rolloutUrl]);
    if (projects == null) {
      _unverifiedRollout(
        'missingProjectService',
        'Protected Compose rollout requires ProjectService.',
      );
    }
    if (kube == null) {
      _unverifiedRollout(
        'missingKubernetesService',
        'Protected Compose rollout requires KubernetesService for image reference checks.',
      );
    }
    if (old == null || oldId == null) {
      _unverifiedRollout(
        'previousContainerMissing',
        'Protected Compose rollout requires exactly one existing container for service "$service".',
      );
    }
    if (oldImage == null) {
      _unverifiedRollout(
        'previousImageUnverified',
        'Protected Compose rollout could not verify the previous container image ID.',
      );
    }
    if (oldRoute == null) {
      _unverifiedRollout(
        'rolloutUrlMissing',
        'Protected Compose rollout requires a valid $_rolloutUrl label on service "$service".',
      );
    }
    if (old.state != ContainerState.running || old.dockerHealth != 'healthy') {
      _unverifiedRollout(
        'previousContainerUnhealthy',
        'Protected Compose rollout requires the previous "$service" container to be running and healthy.',
      );
    }
    if (!(await _registry.currentContainerIds(scope.directory))
        .contains(oldId)) {
      _unverifiedRollout(
        'containerOwnershipUnverified',
        'Previous container $oldId is not registered to ${scope.directory}.',
      );
    }
    if (!await _trustedComposeInputs(
      scope.directory,
      scope.workingDirectory,
      input.files,
      input.envFiles,
    )) {
      _unverifiedRollout(
        'untrustedComposeInputs',
        'Compose files or env files failed local trust verification.',
      );
    }
    final effective = await _readConfig(input);
    final services = effective['services'];
    final role = services is Map ? services[service] : null;
    final reference = role is Map ? role['image'] : null;
    if (effective['name'] != scope.project) {
      _unverifiedRollout(
        'projectNameMismatch',
        'Effective Compose project name does not match "${scope.project}".',
      );
    }
    if (reference is! String) {
      _unverifiedRollout(
        'serviceImageMissing',
        'Service "$service" must declare an explicit image reference for protected rollout.',
      );
    }
    if ((await _route(oldRoute))?.containerId != oldId) {
      _unverifiedRollout(
        'routeProbeMismatch',
        'Rollout probe at $oldRoute did not confirm active container $oldId.',
      );
    }
    final builds = await projects.composeBuildReplacement(
      path: scope.directory,
      directoryIdentity: scope.directoryIdentity,
      previousImageId: oldImage,
      currentReference: reference,
    );
    if (builds == null) {
      _unverifiedRollout(
        'buildReplacementUnverified',
        'Could not pair two project_build records for "$service" ($reference).',
      );
    }

    final rawStaging = await Directory.systemTemp.createTemp(
      'gcm-compose-rollout-',
    );
    final staging = Directory(await rawStaging.resolveSymbolicLinks());
    try {
      final next = File('${staging.path}/next.json');
      final rollback = File('${staging.path}/rollback.json');
      await next.writeAsString(jsonEncode(_literalComposeValue(effective)));
      final rollbackConfig =
          jsonDecode(jsonEncode(effective)) as Map<String, Object?>;
      ((rollbackConfig['services'] as Map)[service] as Map)['image'] = oldImage;
      await rollback.writeAsString(
        jsonEncode(_literalComposeValue(rollbackConfig)),
      );

      List<String> options(File config) => [
        '--project-directory',
        scope.workingDirectory,
        '--project-name',
        scope.project,
        '--file',
        config.path,
        for (final profile in input.profiles) ...['--profile', profile],
      ];
      final nextOptions = options(next);
      final rollbackOptions = options(rollback);
      final hash = await _bridge.composeRun([
        ...(old.image == oldImage ? rollbackOptions : nextOptions),
        'config',
        '--hash',
        service,
      ], timeout: const Duration(seconds: 15));
      final priorHash = old.labels[_configHash];
      if (!hash.ok ||
          hash.outputMayBeIncomplete ||
          priorHash == null ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(priorHash) ||
          hash.stdout.trim().split(RegExp(r'[ ]+')).join(' ') !=
              '$service $priorHash') {
        _unverifiedRollout(
          'configHashMismatch',
          'Compose config hash for "$service" did not match running container $oldId.',
        );
      }
      final validatedRollback = await _bridge.composeRun([
        ...rollbackOptions,
        'config',
        '--format',
        'json',
      ], timeout: const Duration(seconds: 15));
      if (!validatedRollback.ok ||
          validatedRollback.outputMayBeIncomplete ||
          _configImage(validatedRollback.stdout, service) != oldImage) {
        _unverifiedRollout(
          'rollbackConfigInvalid',
          'Rollback Compose configuration for "$service" could not be verified.',
        );
      }
      if (await _registry.directoryIdentity(scope.directory) !=
          scope.directoryIdentity) {
        _unverifiedRollout(
          'directoryIdentityChanged',
          'Management directory identity changed before rollout.',
        );
      }
      if (!await _sameComposeContainers(scope.containers, scope.project)) {
        _unverifiedRollout(
          'containersChangedDuringRollout',
          'Compose containers changed before rollout started.',
        );
      }
      if ((await _route(oldRoute))?.containerId != oldId) {
        _unverifiedRollout(
          'routeProbeMismatch',
          'Rollout probe at $oldRoute changed before rollout started.',
        );
      }

      final result = await _bridge.composeRun([
        ...nextOptions,
        ...command,
      ], timeout: const Duration(seconds: 45));
      if (result.timedOut) {
        throw const GcmException(
          GcmErrorCode.timeout,
          'Compose rollout timed out. Runtime state and recovery require inspection.',
          hint:
              'The previous image was retained. No rollback command was sent.',
        );
      }

      final after = await _readRolloutContainers(scope, input, next.path);
      final newId = await _verifiedRole(
        after,
        scope,
        service,
        oldRoute,
        builds.currentImageId,
      );
      final route = await _route(oldRoute);
      if (!result.ok ||
          newId == null ||
          newId == oldId ||
          after!.containsKey(oldId) ||
          after[newId]?.labels[_configFiles] != next.path ||
          route?.containerId != newId ||
          route?.drained.contains(oldId) != true) {
        await _recoverRollout(
          scope,
          service,
          oldRoute,
          oldImage,
          after,
          next.path,
          input,
          rollback.path,
          rollbackOptions,
        );
      }

      final history = await projects.reclaimImageHistory(
        replacements: [builds.replacement],
        requireKubernetes: false,
        readReplacement: (transition) async {
          if (transition.path != scope.directory ||
              transition.previousImageId != oldImage ||
              transition.currentImageId != builds.currentImageId) {
            return null;
          }
          final latest = await _projectContainers(scope.project);
          final active = await _route(oldRoute);
          if (latest.containsKey(oldId) ||
              latest[newId]?.labels[_configFiles] != next.path ||
              active?.containerId != newId ||
              active?.drained.contains(oldId) != true ||
              await _verifiedRole(
                    latest,
                    scope,
                    service,
                    oldRoute,
                    builds.currentImageId,
                  ) !=
                  newId) {
            return null;
          }
          try {
            return await _staticRolloutReferences(
              input,
              scope,
              service,
              transition,
            );
          } on ImageDeletionBlocked {
            rethrow;
          } on Object {
            return null;
          }
        },
        readKubernetesImages: () =>
            kube.readImageReferences(registry: _registry),
      );
      return _runResult(result, 'up', imageHistory: history);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  Future<Map<String, ContainerSnapshotInfo>?> _readRolloutContainers(
    _ManagedComposeProject scope,
    ComposeProjectInput source,
    String? frozenConfig,
  ) async {
    try {
      return await _registerUpContainers(
        scope,
        source: source,
        frozenConfig: frozenConfig,
      );
    } on Object {
      return null;
    }
  }

  Future<Never> _recoverRollout(
    _ManagedComposeProject scope,
    String service,
    Uri route,
    String oldImage,
    Map<String, ContainerSnapshotInfo>? observed,
    String createdBy,
    ComposeProjectInput source,
    String rollbackConfig,
    List<String> rollbackOptions,
  ) async {
    var restored = false;
    try {
      if (await _registry.directoryIdentity(scope.directory) !=
          scope.directoryIdentity) {
        _unverifiedRollout(
          'directoryIdentityChanged',
          'Management directory identity changed during recovery.',
        );
      }
      var current = await _projectContainers(scope.project);
      var id = await _verifiedRole(current, scope, service, route, oldImage);
      if (id == null || (await _route(route))?.containerId != id) {
        final candidates = _role(current, service).toList();
        if (observed == null ||
            !_sameInstances(observed, current) ||
            !_otherRolesUnchanged(scope.containers, current, service) ||
            candidates.length > 1) {
          _unverifiedRollout(
            'recoveryStateChanged',
            'Compose containers changed unexpectedly during rollout recovery.',
          );
        }
        if (candidates.singleOrNull case final candidate?) {
          final owner = await _registry.currentContainerIds(scope.directory);
          if (!owner.contains(candidate.dockerId) ||
              !await _matchesWorkingDirectory(
                candidate,
                scope.workingDirectory,
              ) ||
              (!scope.containers.containsKey(candidate.dockerId) &&
                  candidate.labels[_configFiles] != createdBy)) {
            _unverifiedRollout(
              'recoveryCandidateUnverified',
              'Candidate container for "$service" failed ownership or config verification.',
            );
          }
        }
        if (!await _sameComposeContainers(current, scope.project)) {
          _unverifiedRollout(
            'containersChangedDuringRecovery',
            'Compose containers changed before rollback started.',
          );
        }
        final rollback = await _bridge.composeRun([
          ...rollbackOptions,
          'up',
          '--detach',
          '--no-deps',
          '--no-build',
          '--pull',
          'never',
          '--wait',
          '--wait-timeout',
          '20',
          service,
        ], timeout: const Duration(seconds: 45));
        if (!rollback.ok) {
          _unverifiedRollout(
            'rollbackCommandFailed',
            'Compose rollback command failed with exit ${rollback.exitCode}.',
          );
        }
        current = await _registerUpContainers(
          scope,
          source: source,
          frozenConfig: rollbackConfig,
        );
        id = await _verifiedRole(current, scope, service, route, oldImage);
      }
      restored = id != null && (await _route(route))?.containerId == id;
    } on Object {
      // Surface a recovery failure without exposing probe URLs or CLI credentials.
    }
    throw GcmException(
      GcmErrorCode.conflict,
      restored
          ? 'Compose rollout failed. The previous image is serving the verified route.'
          : 'Compose rollout failed. Recovery could not be verified. The previous image was retained.',
    );
  }

  Future<bool> _sameComposeContainers(
    Map<String, ContainerSnapshotInfo> before,
    String project,
  ) async {
    final current = await _projectContainers(project);
    return _sameInstances(before, current);
  }

  Future<String?> _verifiedRole(
    Map<String, ContainerSnapshotInfo>? after,
    _ManagedComposeProject scope,
    String service,
    Uri route,
    String image,
  ) async {
    if (after == null ||
        !_otherRolesUnchanged(scope.containers, after, service)) {
      return null;
    }
    final active = _role(after, service).singleOrNull;
    if (active == null ||
        active.state != ContainerState.running ||
        active.dockerHealth != 'healthy' ||
        _nativeImage(active) != image ||
        _localRoute(active.labels[_rolloutUrl]) != route ||
        !await _matchesWorkingDirectory(active, scope.workingDirectory)) {
      return null;
    }
    return active.dockerId;
  }

  Future<List<String>?> _staticRolloutReferences(
    ComposeProjectInput input,
    _ManagedComposeProject scope,
    String role,
    ImageHistoryTransition transition,
  ) async {
    if (!await _trustedComposeInputs(
      scope.directory,
      scope.workingDirectory,
      input.files,
      input.envFiles,
    )) {
      return null;
    }
    final config = await _readConfig(
      ComposeProjectInput(
        files: input.files,
        envFiles: input.envFiles,
        projectName: scope.project,
        profiles: const ['*'],
      ),
      requireComplete: true,
    );
    final aliases = {
      transition.previousReference,
      transition.previousImageId,
      ...transition.previousAliases,
    }.map(_normalizedReference).toSet();
    final references = _matchingStaticReferences(
      config,
      aliases,
      role: role,
      currentReference: transition.currentReference,
    );
    if (references == null || references.isNotEmpty) return references;
    return _registeredComposeImageReferences(
      transition,
      excludedProject: scope.project,
      inspected: {...input.files},
      seen: {
        jsonEncode([scope.project, input.files, input.envFiles]),
      },
    );
  }

  Future<List<String>?> _registeredComposeImageReferences(
    ImageHistoryTransition transition, {
    String? excludedProject,
    Set<String>? inspected,
    Set<String>? seen,
  }) async {
    final aliases = {
      transition.previousReference,
      transition.previousImageId,
      ...transition.previousAliases,
    }.map(_normalizedReference).toSet();
    return _registeredComposeReferences(
      (_, config) => _matchingStaticReferences(config, aliases),
      excludedProject: excludedProject,
      inspected: inspected,
      seen: seen,
      reportUnknownSource: true,
    );
  }

  Future<_ComposeStaticSnapshot> _readStaticSnapshot() {
    final now = DateTime.now();
    final cached = _staticSnapshotCache;
    if (cached != null &&
        now.difference(cached.at) < const Duration(seconds: 2)) {
      return cached.future;
    }
    late final ({DateTime at, Future<_ComposeStaticSnapshot> future}) entry;
    final future = _buildStaticSnapshot().catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      if (identical(_staticSnapshotCache, entry)) {
        _staticSnapshotCache = null;
      }
      Error.throwWithStackTrace(error, stackTrace);
    });
    entry = (at: now, future: future);
    _staticSnapshotCache = entry;
    return future;
  }

  Future<_ComposeStaticSnapshot> _buildStaticSnapshot() async {
    final entries = <_ComposeStaticEntry>[];
    final warnings = <Map<String, Object?>>[];
    var incomplete = false;
    final containers = await _containerService.readRuntimeContainers(
      labels: [ComposeService.projectLabel],
    );
    final owners = await _registry.containerOwners();
    final seenSources = <String>{};
    final inspectedFiles = <String>{};
    final ownedByDirectory = <String, Set<String>>{};
    final sourcesByDirectory = <String, Map<String, ComposeProjectInput>>{};

    Future<bool> loadSource(
      String owner,
      ComposeProjectInput source, {
      String? projectLabelName,
    }) async {
      if (source.files.isEmpty) return false;
      final key = jsonEncode([
        owner,
        source.projectName,
        source.files,
        source.envFiles,
      ]);
      final workingDirectory = File(source.files.first).parent.path;
      if (!await _trustedComposeInputs(
        owner,
        workingDirectory,
        source.files,
        source.envFiles,
      )) {
        return false;
      }
      if (!seenSources.add(key)) return true;
      for (final file in source.files) {
        inspectedFiles.add(jsonEncode([owner, file]));
      }
      final Map<String, Object?> external;
      try {
        external = await _readConfig(
          ComposeProjectInput(
            files: source.files,
            envFiles: source.envFiles,
            projectName: source.projectName,
            profiles: const ['*'],
          ),
          requireComplete: true,
        );
      } on GcmException {
        return false;
      } on FileSystemException {
        return false;
      }
      entries.add((
        owner: owner,
        projectName: projectLabelName ?? source.projectName,
        files: source.files,
        envFiles: source.envFiles,
        dormantPath: null,
        config: external,
      ));
      return true;
    }

    Future<String?> tryCanonical(String path) async {
      try {
        return await _canonicalDirectory(path);
      } on GcmException {
        return null;
      }
    }

    for (final container in containers) {
      final project = container.labels[ComposeService.projectLabel];
      final id = container.dockerId;
      final owner = id == null ? null : owners[id];
      if (project == null || id == null) {
        incomplete = true;
        continue;
      }
      if (owner == null) {
        warnings.add({
          'kind': 'unregisteredComposeContainer',
          'containerId': id,
          'project': project,
        });
        continue;
      }
      final owned = ownedByDirectory[owner] ??= await _registry
          .currentContainerIds(owner);
      if (!owned.contains(id)) {
        warnings.add({
          'kind': 'unregisteredComposeContainer',
          'containerId': id,
          'project': project,
          'directory': owner,
        });
        continue;
      }
      final workingDir = container.labels[ComposeService.workingDirectoryLabel];
      final registeredMap = sourcesByDirectory[owner] ??= await _registry
          .composeSources(owner);
      final registered = registeredMap[id];
      final files =
          registered?.files ?? _composePaths(container.labels[_configFiles]);
      final environment = container.labels[_environmentFiles];
      final envFiles =
          registered?.envFiles ??
          (environment == null ? const <String>[] : _composePaths(environment));
      final String? firstParent = files != null && files.isNotEmpty
          ? await tryCanonical(File(files.first).parent.path)
          : null;
      final String? canonicalWork = workingDir != null
          ? await tryCanonical(workingDir)
          : null;
      if (workingDir == null ||
          files == null ||
          files.isEmpty ||
          envFiles == null ||
          (registered != null && registered.projectName != project) ||
          firstParent == null ||
          canonicalWork == null ||
          firstParent != canonicalWork ||
          !await loadSource(
            owner,
            ComposeProjectInput(
              files: files,
              envFiles: envFiles,
              projectName: project,
            ),
            projectLabelName: project,
          )) {
        incomplete = true;
      }
    }
    for (final path in await _registry.registeredDirectories()) {
      final directory = Directory(path);
      if (!await directory.exists()) continue;
      final identity = await _registry.directoryIdentity(path);
      if (await _registry.cleanupDirectoryStatus(path, identity) !=
          'available') {
        warnings.add({
          'kind': 'unavailableRegisteredDirectory',
          'directory': path,
        });
        continue;
      }
      final registeredMap = sourcesByDirectory[path] ??= await _registry
          .composeSources(path);
      for (final source in registeredMap.values) {
        if (!await loadSource(path, source)) {
          incomplete = true;
        }
      }
      try {
        await for (final entry in directory.list(followLinks: false)) {
          final name = entry.uri.pathSegments.last;
          if (!_composeFilename.hasMatch(name) ||
              _composeOverrideFilename.hasMatch(name) ||
              !inspectedFiles.add(jsonEncode([path, entry.path]))) {
            continue;
          }
          if (entry is! File) continue;
          try {
            if (!await _trustedComposeInputs(path, path, [entry.path], [])) {
              warnings.add({
                'kind': 'untrustedDormantComposeFile',
                'file': entry.path,
                'directory': path,
              });
              continue;
            }
            final dormant = await _readConfig(
              ComposeProjectInput(files: [entry.path], profiles: const ['*']),
              requireComplete: true,
            );
            entries.add((
              owner: path,
              projectName: null,
              files: [entry.path],
              envFiles: const [],
              dormantPath: entry.path,
              config: dormant,
            ));
          } on Object {
            warnings.add({
              'kind': 'invalidDormantComposeFile',
              'file': entry.path,
              'directory': path,
            });
          }
        }
      } on FileSystemException {
        incomplete = true;
      }
    }
    return (entries: entries, warnings: warnings, incomplete: incomplete);
  }

  Future<List<String>?> _registeredComposeReferences(
    List<String>? Function(String path, Map<String, Object?> config) inspect, {
    String? excludedProject,
    Set<String>? inspected,
    Set<String>? seen,
    bool distinguishDirectory = false,
    bool reportUnknownSource = false,
  }) async {
    final excludeDir = Zone.current[#gcmExcludeComposeDirectory] as String?;
    final snapshot = await _readStaticSnapshot();
    if (snapshot.incomplete) return null;
    final references = <String>[];
    final seenSources = seen ?? <String>{};
    final inspectedFiles = inspected ?? <String>{};
    String fileKey(String owner, String path) =>
        distinguishDirectory ? jsonEncode([owner, path]) : path;
    for (final entry in snapshot.entries) {
      if (excludeDir != null && entry.owner == excludeDir) continue;
      if (excludedProject != null && entry.projectName == excludedProject) {
        continue;
      }
      if (entry.dormantPath case final dormantPath?) {
        if (!inspectedFiles.add(fileKey(entry.owner, dormantPath))) continue;
        final uses = inspect(entry.owner, entry.config);
        if (uses == null) return null;
        references.addAll(uses.map((use) => '$dormantPath:$use'));
        continue;
      }
      final key = jsonEncode([
        if (distinguishDirectory) entry.owner,
        entry.projectName,
        entry.files,
        entry.envFiles,
      ]);
      if (!seenSources.add(key)) continue;
      inspectedFiles.addAll(
        entry.files.map((path) => fileKey(entry.owner, path)),
      );
      final uses = inspect(entry.owner, entry.config);
      if (uses == null) return null;
      references.addAll(uses.map((use) => '${entry.projectName}/$use'));
    }
    return references.toSet().toList();
  }

  Future<bool> _trustedComposeInputs(
    String owner,
    String workingDirectory,
    List<String> files,
    List<String> envFiles,
  ) async {
    if (files.isEmpty) return false;
    try {
      if (await _canonicalDirectory(owner) != owner ||
          await _canonicalDirectory(workingDirectory) != workingDirectory ||
          !_withinDirectory(owner, workingDirectory)) {
        return false;
      }
      final dotenv = File('$workingDirectory/.env');
      final readPaths = [
        ...files,
        ...envFiles,
        if (await dotenv.exists()) dotenv.path,
      ];
      for (final path in readPaths) {
        if (!_withinDirectory(owner, path) ||
            await File(path).resolveSymbolicLinks() != path ||
            await FileSystemEntity.type(path, followLinks: false) !=
                FileSystemEntityType.file) {
          return false;
        }
      }
      for (final file in files) {
        await ComposeConfigValidator.readLocalSnapshot(file);
      }
      return true;
    } on FileSystemException {
      return false;
    } on GcmException {
      return false;
    }
  }

  Future<Map<String, Object?>?> _trustedVolumeConfig(
    String path,
    ComposeProjectInput source,
  ) async {
    if (!await _trustedComposeInputs(
      path,
      File(source.files.first).parent.path,
      source.files,
      source.envFiles,
    )) {
      return null;
    }
    return _readConfig(
      ComposeProjectInput(
        files: source.files,
        envFiles: source.envFiles,
        projectName: source.projectName,
        profiles: const ['*'],
      ),
      requireComplete: true,
    );
  }
}

bool _withinDirectory(String directory, String path) =>
    path == directory ||
    path.startsWith(directory == '/' ? '/' : '$directory/');

final _composeFilename = RegExp(
  r'^(?:docker-)?compose(?:[.-][^.]+)*[.](?:yaml|yml|json)$',
);

final _composeOverrideFilename = RegExp(
  r'^(?:docker-)?compose[.-].*override.*[.](?:yaml|yml|json)$',
);

typedef _ComposeStaticEntry = ({
  String owner,
  String? projectName,
  List<String> files,
  List<String> envFiles,
  String? dormantPath,
  Map<String, Object?> config,
});

typedef _ComposeStaticSnapshot = ({
  List<_ComposeStaticEntry> entries,
  List<Map<String, Object?>> warnings,
  bool incomplete,
});

List<String>? _composePaths(String? value) {
  final parts = value?.split(',');
  return parts != null && parts.every((part) => part.startsWith('/'))
      ? parts
      : null;
}

List<String>? _matchingStaticReferences(
  Map<String, Object?> config,
  Set<String> aliases, {
  String? role,
  String? currentReference,
}) {
  final services = config['services'];
  if (services is! Map || services.isEmpty) return null;
  final references = <String>[];
  for (final entry in services.entries) {
    final service = entry.value;
    if (entry.key is! String || service is! Map) return null;
    final image = service['image'];
    final labels = service['labels'];
    final rollback = labels is Map ? labels[_rollbackImage] : null;
    if (entry.key == role) {
      if (image != currentReference) return null;
      if (rollback != 'none') references.add('${entry.key}:rollback');
    } else if (image is String &&
        aliases.contains(_normalizedReference(image))) {
      references.add('${entry.key}:image');
    }
    if (rollback is String &&
        aliases.contains(_normalizedReference(rollback))) {
      references.add('${entry.key}:rollback');
    }
  }
  return references.toSet().toList();
}

Never _unverifiedRollout(String reasonCode, String detail) =>
    throw GcmException(GcmErrorCode.conflict, detail, hint: reasonCode);

Iterable<ContainerSnapshotInfo> _role(
  Map<String, ContainerSnapshotInfo> containers,
  String service,
) => containers.values.where(
  (row) =>
      row.labels[ComposeService.serviceLabel] == service &&
      row.labels['com.docker.compose.oneoff']?.toLowerCase() != 'true',
);

bool _sameInstance(
  ContainerSnapshotInfo expected,
  ContainerSnapshotInfo? current,
) =>
    current != null &&
    expected.state == current.state &&
    expected.dockerHealth == current.dockerHealth &&
    _nativeImage(expected) == _nativeImage(current) &&
    expected.labels[ComposeService.serviceLabel] ==
        current.labels[ComposeService.serviceLabel];

bool _sameInstances(
  Map<String, ContainerSnapshotInfo> checked,
  Map<String, ContainerSnapshotInfo> current,
) =>
    checked.length == current.length &&
    checked.entries.every(
      (entry) => _sameInstance(entry.value, current[entry.key]),
    );

bool _otherRolesUnchanged(
  Map<String, ContainerSnapshotInfo> before,
  Map<String, ContainerSnapshotInfo> after,
  String role,
) {
  final replaced = _role(before, role).map((row) => row.dockerId).toSet();
  final old = before.entries.where((row) => !replaced.contains(row.key));
  return old.length == after.length - _role(after, role).length &&
      old.every((entry) => _sameInstance(entry.value, after[entry.key]));
}

String? _nativeImage(ContainerSnapshotInfo row) {
  final raw = row.rawConfiguration['docker'];
  final id = raw is Map ? raw['Image'] : null;
  return id is String && isFullImageId(id) ? id : null;
}

List<Map<String, Object?>> _unverifiedRollouts(
  Map<String, ContainerSnapshotInfo> before,
  Map<String, ContainerSnapshotInfo> after,
) {
  final changed = <String, String>{};
  for (final old in before.values) {
    final id = _nativeImage(old);
    final role = old.labels[ComposeService.serviceLabel];
    if (id == null || role == null || after.containsKey(old.dockerId)) continue;
    if (_role(after, role).any((now) {
      final image = _nativeImage(now);
      return image != null && image != id;
    })) {
      changed[role] = id;
    }
  }
  return [
    for (final entry in changed.entries)
      {
        'service': entry.key,
        'identity': entry.value,
        'result': 'retained',
        'reason': 'replacementUnverified',
      },
  ];
}

String _normalizedReference(String reference) {
  if (reference.contains('@')) return reference.split('@').last;
  if (isFullImageId(reference)) return reference;
  final parts = splitImageReference(reference);
  final name = parts.name
      .replaceFirst(RegExp(r'^(docker[.]io|index[.]docker[.]io)/'), '')
      .replaceFirst(RegExp(r'^library/'), '');
  return '$name:${parts.tag ?? 'latest'}';
}

Object? _literalComposeValue(Object? value) => switch (value) {
  String text => text.replaceAll(r'$', r'$$'),
  List<Object?> list => list.map(_literalComposeValue).toList(),
  Map<String, Object?> map => map.map(
    (k, v) => MapEntry(k, _literalComposeValue(v)),
  ),
  _ => value,
};

String? _configImage(String output, String service) {
  final Object? model;
  try {
    model = jsonDecode(output);
  } on FormatException {
    return null;
  }
  final services = model is Map ? model['services'] : null;
  final role = services is Map ? services[service] : null;
  final image = role is Map ? role['image'] : null;
  return image is String ? image : null;
}

Uri? _localRoute(String? value) {
  final uri = value == null ? null : Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'http' ||
      uri.host != '127.0.0.1' ||
      !uri.hasPort ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      uri.hasQuery) {
    return null;
  }
  return uri;
}

Future<_RouteResponse?> _route(Uri uri) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 2)
    ..findProxy = ((_) => 'DIRECT');
  try {
    return await (() async {
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) return null;
      final data = <int>[];
      await for (final chunk in response) {
        if (data.length + chunk.length > 8192) return null;
        data.addAll(chunk);
      }
      final payload = jsonDecode(utf8.decode(data));
      final id = payload is Map ? payload['containerId'] : null;
      final drained = payload is Map ? payload['drainedContainerIds'] : null;
      if (id is! String ||
          drained is! List ||
          drained.any((id) => id is! String)) {
        return null;
      }
      return (containerId: id, drained: drained.cast<String>().toSet());
    })().timeout(const Duration(seconds: 3));
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}

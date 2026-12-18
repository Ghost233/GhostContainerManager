library;

// Private fields assigned from named parameters (T1b precedent).
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../bridge/container_bridge.dart';
import '../bridge/docker_container_bridge.dart' show DockerContainerBridge;
import 'compose_config_validator.dart';
import 'compose_event.dart';
import 'compose_project_input.dart';
import 'container_models.dart';
import 'container_service.dart';
import 'directory_registry.dart';
import 'docker_volume_identity.dart';
import 'errors.dart';
import 'image_models.dart' show isFullImageId, splitImageReference;
import 'image_service.dart' show ImageDeletionBlocked;
import 'kubernetes_service.dart';
import 'project_cleanup.dart';
import 'project_service.dart'
    show ProjectDesktopProtection, ProjectService, ProjectServiceImageHistory;
import 'resource_protection.dart';
import 'system_parser.dart'
    show decodeJsonLinesOrArray, validateDockerKeyValueMap;

part 'compose_rollout.dart';
part 'compose_tasks.dart';

/// Result of the `docker compose --help` plugin-presence probe.
class ComposePluginStatus {
  const ComposePluginStatus({required this.installed, required this.detail});

  final bool installed;

  /// First lines of `--help` output, or the failure description.
  final String detail;
}

/// Raw passthrough result of `compose up|down` (human text, never JSON).
class ComposeRunResult {
  const ComposeRunResult({
    required this.exitCode,
    required this.output,
    required this.truncated,
    this.imageHistory = const [],
  });

  final int exitCode;

  /// stdout followed by stderr (when non-empty).
  final String output;

  /// True when [output] was cut to [ComposeService.maxOutputBytes] (tail
  /// kept — errors and final summaries live at the end).
  final bool truncated;
  final List<Map<String, Object?>> imageHistory;

  Map<String, Object?> toWire() => <String, Object?>{
    'exitCode': exitCode,
    'output': output,
    'truncated': truncated,
    if (imageHistory.isNotEmpty) 'imageHistory': imageHistory,
  };
}

/// One service inside a compose project (label-derived).
class ComposeProjectService {
  const ComposeProjectService({
    required this.serviceName,
    required this.containerId,
    required this.state,
    this.health,
    this.failure,
  });

  final String serviceName;
  final String containerId;
  final ContainerState state;
  final String? health;
  final String? failure;

  Map<String, Object?> toWire() => <String, Object?>{
    'service': serviceName,
    'containerId': containerId,
    'state': state.wireName,
    'health': health,
  };
}

/// Structured row returned by `docker compose ps --format json`.
class ComposeServiceStatus {
  const ComposeServiceStatus({
    required this.id,
    required this.name,
    required this.service,
    required this.project,
    required this.image,
    required this.state,
    required this.status,
    this.health,
    this.exitCode,
    this.publishers = const <PublishedPort>[],
    this.portsText,
  });

  final String id;
  final String name;
  final String service;
  final String project;
  final String image;
  final String state;
  final String status;
  final String? health;
  final int? exitCode;
  final List<PublishedPort> publishers;
  final String? portsText;

  List<PublishedPort> get ports => publishers;

  Map<String, Object?> toWire() => <String, Object?>{
    'id': id,
    'name': name,
    'service': service,
    'project': project,
    'image': image,
    'state': state,
    'status': status,
    'health': ?health,
    'exitCode': ?exitCode,
    'ports': publishers.map((p) => p.toJson()).toList(growable: false),
    'portsText': ?portsText,
  };
}

/// A compose project aggregated from container labels.
class ComposeProject {
  const ComposeProject({required this.name, required this.services});

  final String name;
  final List<ComposeProjectService> services;

  int get runningCount => services
      .where((service) => service.state == ContainerState.running)
      .length;

  Map<String, Object?> toWire() => <String, Object?>{
    'name': name,
    'runningCount': runningCount,
    'services': services
        .map((service) => service.toWire())
        .toList(growable: false),
  };
}

/// Observed Compose identity and, when verified, its registered source.
class ComposeBrowseProject extends ComposeProject {
  const ComposeBrowseProject({
    required super.name,
    required super.services,
    required this.identity,
    this.workingDirectory,
    this.configFiles,
    this.managedDirectory,
    this.directoryIdentity,
    this.source,
  });

  /// Stable within the observed inventory; opaque to callers.
  final String identity;
  final String? workingDirectory;
  final String? configFiles;
  final String? managedDirectory;

  /// Verified directory lifetime, to be rechecked before an action.
  final String? directoryIdentity;
  final ComposeProjectInput? source;
}

typedef _ManagedComposeProject = ({
  String project,
  String directory,
  String workingDirectory,
  String directoryIdentity,
  List<String> arguments,
  Map<String, ContainerSnapshotInfo> containers,
});

class ComposeService {
  ComposeService({
    required ContainerBridge bridge,
    required ContainerService containerService,
    DirectoryRegistry? directoryRegistry,
    this.projectService,
    this.kubernetes,
    int maxOutputBytes = defaultMaxOutputBytes,
    this.onChanged,
  }) : _bridge = bridge,
       _containerService = containerService,
       _directoryRegistry = directoryRegistry,
       maxOutputBytes = maxOutputBytes;

  final ContainerBridge _bridge;
  final ContainerService _containerService;
  final DirectoryRegistry? _directoryRegistry;
  final ProjectService? projectService;
  final KubernetesService? kubernetes;
  final void Function()? onChanged;
  final _tasks = <String, _ComposeTask>{};
  ({DateTime at, Future<_ComposeStaticSnapshot> future})? _staticSnapshotCache;

  Future<BridgeCommandResult> _runComplete(
    List<String> arguments, {
    Duration? timeout,
  }) {
    final bridge = _bridge;
    if (bridge is DockerContainerBridge) {
      return bridge.cliRunBounded(arguments, timeout: timeout);
    }
    return bridge.cliRun(arguments, timeout: timeout);
  }

  /// Same 64 KiB cap as container_exec (#19 shell/pty analogy).
  static const int defaultMaxOutputBytes = 64 * 1024;
  static const int maxCompletedTasks = 100;
  final int maxOutputBytes;

  void _pruneCompletedTasks() {
    var completedCount = 0;
    for (final task in _tasks.values) {
      if (task.done.isCompleted) completedCount++;
    }
    if (completedCount <= maxCompletedTasks) return;
    var toRemove = completedCount - maxCompletedTasks;
    final keysToRemove = <String>[];
    for (final entry in _tasks.entries) {
      if (entry.value.done.isCompleted) {
        keysToRemove.add(entry.key);
        if (--toRemove == 0) break;
      }
    }
    for (final key in keysToRemove) {
      _tasks.remove(key);
    }
  }

  static const String projectLabel = 'com.docker.compose.project';
  static const String serviceLabel = 'com.docker.compose.service';
  static const String workingDirectoryLabel =
      'com.docker.compose.project.working_dir';
  static const String configFilesLabel =
      'com.docker.compose.project.config_files';

  static const String installHint =
      'Install standard Docker Compose and verify docker compose version.';

  Future<ComposePluginStatus> detect() async {
    final result = await _bridge.composeHelp();
    if (result.exitCode == 0 &&
        result.stdout.contains('up') &&
        result.stdout.contains('down')) {
      return ComposePluginStatus(
        installed: true,
        detail: _firstLines(result.stdout),
      );
    }
    return ComposePluginStatus(
      installed: false,
      detail: result.stderr.trim().isEmpty
          ? 'exit ${result.exitCode}: ${_firstLines(result.stdout)}'
          : result.stderr.trim(),
    );
  }

  /// Throws when the Compose plugin is absent.
  Future<void> _requirePlugin() async {
    final status = await detect();
    if (!status.installed) {
      throw GcmException(
        GcmErrorCode.notFound,
        'The compose plugin is not installed.',
        hint: installHint,
      );
    }
  }

  /// Compose projects currently present, aggregated from container labels.
  Future<List<ComposeProject>> listProjects({
    String? path,
    String? projectName,
    String? service,
  }) async {
    final directory = path == null ? null : await _canonicalDirectory(path);
    final ownedIds = directory == null
        ? null
        : await _registry.currentContainerIds(directory);
    final containers = await _containerService.readRuntimeContainers(
      labels: [
        projectName == null ? projectLabel : '$projectLabel=$projectName',
        if (service != null) '$serviceLabel=$service',
      ],
    );
    final byProject = <String, List<ComposeProjectService>>{};
    for (final container in containers) {
      final project = container.labels[projectLabel];
      if (project == null || project.isEmpty) continue;
      if (projectName != null && project != projectName) continue;
      final serviceName = container.labels[serviceLabel] ?? '';
      if (service != null && serviceName != service) continue;
      if (ownedIds != null && !ownedIds.contains(container.dockerId)) continue;
      byProject
          .putIfAbsent(project, () => <ComposeProjectService>[])
          .add(
            ComposeProjectService(
              serviceName: serviceName,
              containerId: container.dockerId ?? container.id,
              state: container.state,
              health: container.dockerHealth,
            ),
          );
    }
    return byProject.entries
        .map(
          (entry) => ComposeProject(
            name: entry.key,
            services: List.unmodifiable(entry.value),
          ),
        )
        .toList(growable: false);
  }

  /// Browses observed identities without changing the legacy name aggregation.
  /// Labels alone never establish managed ownership or a trusted input.
  Future<List<ComposeBrowseProject>> listBrowseProjects() async {
    final containers = await _containerService.readRuntimeContainers(
      labels: [projectLabel],
    );
    final groups = <String, List<ContainerSnapshotInfo>>{};
    for (final container in containers) {
      final name = container.labels[projectLabel];
      if (name == null || name.isEmpty) continue;
      final working = container.labels[workingDirectoryLabel];
      final files = container.labels[configFilesLabel];
      final key = jsonEncode([
        name,
        working,
        files,
        if (working == null ||
            working.isEmpty ||
            files == null ||
            files.isEmpty)
          container.dockerId ?? container.id,
      ]);
      groups.putIfAbsent(key, () => []).add(container);
    }
    final registry = _directoryRegistry;
    final owners = registry == null
        ? <String, String>{}
        : await registry.containerOwners();
    final active = <String, Set<String>>{};
    final sources = <String, Map<String, ComposeProjectInput>>{};
    final result = <ComposeBrowseProject>[];
    for (final entry in groups.entries) {
      final first = entry.value.first;
      final name = first.labels[projectLabel]!;
      final working = first.labels[workingDirectoryLabel];
      final files = first.labels[configFilesLabel];
      String? owner;
      String? directoryIdentity;
      ComposeProjectInput? source;
      if (registry != null) {
        final candidate = owners[first.dockerId];
        if (candidate != null) {
          final ids = active[candidate] ??= await registry.currentContainerIds(
            candidate,
          );
          final currentIdentity = await registry.directoryIdentity(candidate);
          if (currentIdentity != null &&
              await registry.cleanupDirectoryStatus(
                    candidate,
                    currentIdentity,
                  ) ==
                  'available' &&
              entry.value.every(
                (c) =>
                    c.dockerId != null &&
                    owners[c.dockerId] == candidate &&
                    ids.contains(c.dockerId),
              )) {
            final recorded = sources[candidate] ??= await registry
                .composeSources(candidate);
            final inputs = entry.value
                .map((c) => recorded[c.dockerId])
                .toList();
            final firstInput = inputs.first;
            var workingMatches = false;
            if (firstInput != null) {
              try {
                workingMatches = await _matchesWorkingDirectory(
                  first,
                  await _canonicalDirectory(
                    File(firstInput.files.first).parent.path,
                  ),
                );
              } on GcmException {
                // A missing or changed source cannot establish a trusted input.
              }
            }
            if (firstInput != null &&
                firstInput.projectName == name &&
                firstInput.files.join(',') == files &&
                workingMatches &&
                inputs.every(
                  (input) =>
                      input != null &&
                      jsonEncode(input.arguments) ==
                          jsonEncode(firstInput.arguments),
                )) {
              source = firstInput;
            }
            if (await registry.directoryIdentity(candidate) ==
                    currentIdentity &&
                await registry.cleanupDirectoryStatus(
                      candidate,
                      currentIdentity,
                    ) ==
                    'available') {
              owner = candidate;
              directoryIdentity = currentIdentity;
            } else {
              source = null;
            }
          }
        }
      }
      result.add(
        ComposeBrowseProject(
          name: name,
          identity: entry.key,
          workingDirectory: working,
          configFiles: files,
          managedDirectory: owner,
          directoryIdentity: directoryIdentity,
          source: source,
          services: List.unmodifiable(
            entry.value.map(
              (c) => ComposeProjectService(
                serviceName: c.labels[serviceLabel] ?? '',
                containerId: c.dockerId ?? c.id,
                state: c.state,
                health: c.dockerHealth,
                failure: c.failure,
              ),
            ),
          ),
        ),
      );
    }
    return result;
  }

  Future<Map<String, Object?>> validateConfig(
    String file, {
    bool summary = false,
  }) => ComposeConfigValidator(_bridge).validate(file, summary: summary);

  /// Reads retained events by their recorded identity, even after removal.
  Future<List<ComposeEvent>> readEvents({
    String? path,
    String? projectName,
    String? service,
    String? containerId,
    String? since,
  }) async {
    if (containerId != null &&
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(containerId)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Provide the full Docker container ID for historical queries.',
      );
    }
    if ([projectName, service, since].whereType<String>().any(
      (value) => value.trim().isEmpty || value.contains('\x00'),
    )) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Event filter values must be non-empty and contain no NULs.',
      );
    }
    final directory = path == null ? null : await _canonicalDirectory(path);
    final ownedIds = directory == null
        ? null
        : await _registry.currentContainerIds(directory);
    final composeOnly =
        containerId == null || projectName != null || service != null;
    final result = await _runComplete([
      'events',
      '--since',
      since ?? '1',
      '--until',
      DateTime.now().toUtc().toIso8601String(),
      '--format',
      '{{json .}}',
      '--filter',
      'type=container',
      for (final action in ComposeEvent.actions) ...[
        '--filter',
        'event=$action',
      ],
      if (composeOnly) ...[
        '--filter',
        projectName == null
            ? 'label=$projectLabel'
            : 'label=$projectLabel=$projectName',
      ],
      if (service != null) ...['--filter', 'label=$serviceLabel=$service'],
      if (containerId != null) ...['--filter', 'container=$containerId'],
    ], timeout: const Duration(seconds: 15));
    if (!result.ok || result.outputMayBeIncomplete) {
      throw GcmException(
        result.timedOut ? GcmErrorCode.timeout : GcmErrorCode.internal,
        result.ok
            ? 'Docker event history output may be incomplete.'
            : 'Docker event query failed (exit ${result.exitCode}).',
        hint: result.stderr.trim().isEmpty ? null : result.stderr.trim(),
        source: 'cli',
      );
    }
    try {
      return [
        for (final line in const LineSplitter().convert(result.stdout))
          if (line.trim().isNotEmpty)
            if (ComposeEvent.fromDocker(jsonDecode(line)) case final event?)
              if ((!composeOnly || event.projectName != null) &&
                  (projectName == null || event.projectName == projectName) &&
                  (service == null || event.service == service) &&
                  (containerId == null || event.containerId == containerId) &&
                  (ownedIds == null || ownedIds.contains(event.containerId)))
                event,
      ];
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        'Docker returned malformed container event data.',
        source: 'cli',
        cause: error,
      );
    }
  }

  /// Renders the effective model using the same global options as Compose.
  Future<Map<String, Object?>> effectiveConfig(ComposeProjectInput input) =>
      _readConfig(input);

  Future<Map<String, Object?>> _readConfig(
    ComposeProjectInput input, {
    bool nameOnly = false,
    bool requireComplete = false,
  }) async {
    final result = await _bridge.composeRun([
      ...input.arguments,
      'config',
      if (nameOnly) '--no-consistency',
      '--format',
      'json',
    ], timeout: const Duration(seconds: 30));
    if (result.timedOut) {
      throw const GcmException(
        GcmErrorCode.timeout,
        'Compose effective configuration timed out.',
        source: 'cli',
      );
    }
    if (!result.ok) {
      final diagnostic = result.stderr.trim().isEmpty
          ? result.stdout.trim()
          : result.stderr.trim();
      throw GcmException(
        result.exitCode == 127
            ? GcmErrorCode.runtimeUnavailable
            : GcmErrorCode.invalidArgument,
        'Compose config failed (exit ${result.exitCode}).',
        hint: diagnostic.isEmpty ? null : _truncate(diagnostic).value,
        source: 'cli',
      );
    }
    if (result.outputMayBeIncomplete) {
      throw const GcmException(
        GcmErrorCode.internal,
        'Compose effective configuration output is incomplete.',
        source: 'cli',
      );
    }
    try {
      final config = jsonDecode(result.stdout);
      if (config is Map<String, Object?>) return config;
    } on FormatException {
      // Report an invalid CLI response without treating it as configuration.
    }
    throw const GcmException(
      GcmErrorCode.internal,
      'Compose config did not return a JSON object.',
      source: 'cli',
    );
  }

  /// `docker compose up`. [file] must be an absolute path (the CLI runs
  /// with an unspecified working directory, so relative paths are unsafe).
  Future<ComposeRunResult> up({
    required String file,
    String? projectName,
    bool dryRun = false,
    bool forceRecreate = false,
    String pull = 'missing',
  }) => upProject(
    ComposeProjectInput(
      files: [file],
      projectName: projectName == '' ? null : projectName,
    ),
    dryRun: dryRun,
    forceRecreate: forceRecreate,
    pull: pull,
  );

  Future<ComposeRunResult> upProject(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool noDeps = false,
    bool wait = false,
    bool build = false,
    bool noBuild = false,
    bool dryRun = false,
    bool forceRecreate = false,
    String? pull,
    bool protectRollout = false,
  }) {
    final pullPolicy = protectRollout
        ? 'never'
        : pull ?? (path == null ? 'missing' : null);
    const allowedPull = <String>{'missing', 'always', 'never'};
    if (pullPolicy != null && !allowedPull.contains(pullPolicy)) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid pull policy "$pull".',
        hint: 'Allowed values: ${allowedPull.join(', ')}.',
      );
    }
    if (build && noBuild) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose build and noBuild are mutually exclusive.',
      );
    }
    for (final service in services) {
      _validateService(service);
    }
    if (protectRollout &&
        (path == null ||
            dryRun ||
            services.length != 1 ||
            build ||
            (pull != null && pull != 'never') ||
            forceRecreate)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Protected Compose rollout requires a management path and one service without dry run, build, pull or forced recreation.',
      );
    }
    final command = <String>[
      if (dryRun) '--dry-run',
      'up',
      '--detach',
      if (noDeps || protectRollout) '--no-deps',
      if (wait || protectRollout) '--wait',
      if (protectRollout) ...['--wait-timeout', '20'],
      if (forceRecreate) '--force-recreate',
      if (build) '--build',
      if (noBuild || protectRollout) '--no-build',
      if (pullPolicy != null) ...['--pull', pullPolicy],
      ...services,
    ];
    if (path == null) return _run([...input.arguments, ...command], 'up');
    return _upInDirectory(
      input,
      path,
      command,
      dryRun: dryRun,
      protectedService: protectRollout ? services.single : null,
    );
  }

  /// Runs an attached one-off and verifies its exit before removing it.
  Future<
    ({
      String containerId,
      ContainerExecResult output,
      bool removed,
      String? resourceWarning,
    })
  >
  runService(
    ComposeProjectInput input, {
    required String path,
    required String service,
    List<String> command = const [],
    String? entrypoint,
    String? stdin,
    List<String> volumes = const [],
    bool noDeps = false,
    bool rm = true,
  }) {
    final name = _newTaskName();
    final arguments = _taskArguments(
      name,
      service,
      command,
      entrypoint,
      stdin,
      volumes,
      noDeps,
    );
    return _withManagedProject(input, path, (scope) async {
      final captured = await _captureTask(scope, arguments, stdin);
      final exit = await _verifyTaskExit(scope, service, name, captured);
      return _collectTask(scope, exit, name, captured, rm: rm);
    });
  }

  /// Starts an attached one-off owned by this service instance.
  Map<String, Object?> submitTask(
    ComposeProjectInput input, {
    required String path,
    required String service,
    List<String> command = const [],
    String? entrypoint,
    String? stdin,
    List<String> volumes = const [],
    bool noDeps = false,
    bool rm = true,
  }) {
    final name = _newTaskName();
    final arguments = _taskArguments(
      name,
      service,
      command,
      entrypoint,
      stdin,
      volumes,
      noDeps,
    );
    final task = _tasks[name] = _ComposeTask(name, service, this);
    unawaited(task.run(input, path, arguments, stdin, rm));
    onChanged?.call();
    return task._view('starting');
  }

  /// Lists in-memory background Compose tasks tracked by this service instance
  /// (newest first) without issuing Docker CLI calls.
  List<Map<String, Object?>> listTasks({
    String? project,
    bool includeCompleted = true,
  }) {
    final rows = _tasks.values
        .toList(growable: false)
        .reversed
        .where((task) {
          if (!includeCompleted && task.done.isCompleted) return false;
          if (project != null && task.project != project) return false;
          return true;
        })
        .map((task) => task.snapshot())
        .toList(growable: false);
    return List<Map<String, Object?>>.unmodifiable(rows);
  }

  Future<Map<String, Object?>> taskStatus(String taskId) =>
      _task(taskId).status();

  Future<Map<String, Object?>> waitTask(String taskId) => _task(taskId).wait();

  Future<Map<String, Object?>> cancelTask(String taskId) =>
      _task(taskId).cancel();

  _ComposeTask _task(String id) =>
      _tasks[id] ??
      (throw GcmException(
        GcmErrorCode.notFound,
        'Unknown Compose task "$id".',
      ));

  static String _newTaskName() {
    final random = Random.secure();
    final suffix = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return 'gcm-task-$suffix';
  }

  static List<String> _taskArguments(
    String name,
    String service,
    List<String> command,
    String? entrypoint,
    String? stdin,
    List<String> volumes,
    bool noDeps,
  ) {
    _validateService(service);
    if ([
          ...command,
          ?entrypoint,
          ...volumes,
        ].any((value) => value.contains('\x00')) ||
        volumes.any((volume) => volume.trim().isEmpty)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose run requires valid arguments, entrypoint and volume mappings.',
      );
    }
    // Native --rm removes the container before its identity can be inspected.
    return [
      '--progress',
      'quiet',
      'run',
      '--no-tty',
      '--interactive=${stdin != null}',
      '--name',
      name,
      '--label',
      '$composeTaskLabel=$name',
      if (noDeps) '--no-deps',
      if (entrypoint != null) '--entrypoint=$entrypoint',
      for (final volume in volumes) '--volume=$volume',
      service,
      ...command,
    ];
  }

  Future<BridgeExecResult> _captureTask(
    _ManagedComposeProject scope,
    List<String> arguments,
    String? stdin,
  ) => _bridge.composeCapture(
    [...scope.arguments, ...arguments],
    stdin: stdin,
    timeoutSeconds: null,
  );

  Future<_ComposeTaskResult> _collectTask(
    _ManagedComposeProject scope,
    _ComposeTaskContainer exit,
    String name,
    BridgeExecResult result, {
    required bool rm,
  }) async {
    final id = exit.id;
    final output = ContainerExecResult(
      exitCode: exit.exitCode,
      stdout: result.stdout,
      stderr: result.stderr,
      stdoutTruncated: result.stdoutTruncated,
      stderrTruncated: result.stderrTruncated,
    );
    var removed = false;
    final attachmentWarning = output.exitCode == result.exitCode
        ? null
        : 'Compose attachment returned exit ${result.exitCode}; Docker verified '
              'container exit ${output.exitCode}. Review the captured output and '
              'retained container $id.';
    final remove = rm && attachmentWarning == null;
    String? resourceWarning;
    try {
      if (remove) {
        final removal = await _bridge.cliRun([
          'container',
          'rm',
          '--volumes',
          id,
        ]);
        removed = removal.ok;
        if (!removed) {
          resourceWarning =
              'Docker did not confirm removal of container $id '
              '(exit ${removal.exitCode}).';
        }
      } else {
        await _registry.registerRetainedContainer(
          scope.directory,
          id,
          name,
          expectedDirectoryIdentity: scope.directoryIdentity,
        );
      }
    } catch (_) {
      resourceWarning = remove
          ? 'Docker did not confirm removal of container $id.'
          : 'Could not record retained container $id in the management directory.';
    }
    return (
      containerId: id,
      output: output,
      removed: removed,
      resourceWarning: attachmentWarning == null
          ? resourceWarning
          : [attachmentWarning, ?resourceWarning].join(' '),
    );
  }

  Future<_ComposeTaskContainer> _verifyTaskExit(
    _ManagedComposeProject scope,
    String service,
    String name,
    BridgeExecResult result, {
    String? containerId,
    int? waitedCode,
  }) async {
    if (result.timedOut) {
      throw GcmException(
        GcmErrorCode.timeout,
        'compose run timed out before its output and exit could be verified.',
        hint: 'Check Docker for the one-off container $name.',
        source: 'cli',
      );
    }
    final inspection = await _inspectTask(
      scope.project,
      service,
      name,
      id: containerId,
    );
    final container = inspection.container;
    if (container != null &&
        !scope.containers.containsKey(container.id) &&
        container.status == 'exited') {
      if (container.exitCode == (waitedCode ?? result.exitCode)) {
        return container;
      }
      if (waitedCode != null) {
        throw const GcmException(
          GcmErrorCode.internal,
          'Docker wait disagrees with the verified Compose task exit code.',
          source: 'cli',
        );
      }
    }
    throw GcmException(
      inspection.timedOut ? GcmErrorCode.timeout : GcmErrorCode.internal,
      'compose run exited ${result.exitCode} without verified container exit evidence.',
      hint: 'Check Docker for one-off container $name. ${result.stderr}'
          .trimRight(),
      source: 'cli',
    );
  }

  Future<({_ComposeTaskContainer? container, bool timedOut})> _inspectTask(
    String project,
    String service,
    String name, {
    String? id,
  }) async {
    final inspected = await _bridge.cliRun([
      'container',
      'inspect',
      '--format',
      '[{{json (index . "Id")}},'
          '{{with (index . "Config")}}{{json (index . "Labels")}}'
          '{{else}}null{{end}},'
          '{{json (index . "State")}}]',
      id ?? name,
    ]);
    if (inspected.ok && !inspected.outputMayBeIncomplete) {
      try {
        if (jsonDecode(inspected.stdout)
            case [String fullId, Map labels, Map state]
            when RegExp(r'^[0-9a-f]{64}$').hasMatch(fullId) &&
                (id == null || fullId == id) &&
                labels[composeTaskLabel] == name &&
                labels[projectLabel] == project &&
                labels[serviceLabel] == service &&
                state['Status'] is String &&
                state['Error'] == '' &&
                state['ExitCode'] is int) {
          return (
            container: (
              id: fullId,
              status: state['Status'] as String,
              exitCode: state['ExitCode'] as int,
            ),
            timedOut: false,
          );
        }
      } on FormatException {
        // Treat malformed inspect data as missing runtime evidence.
      }
    }
    return (container: null, timedOut: inspected.timedOut);
  }

  Future<ContainerExecResult> execService(
    ComposeProjectInput input, {
    required String path,
    required String service,
    required List<String> command,
    int? index,
  }) async {
    _validateService(service, index: index);
    if (command.isEmpty ||
        command.first.isEmpty ||
        command.any((argument) => argument.contains('\x00'))) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose exec requires a command with valid arguments.',
      );
    }
    final result = await _captureService(input, path, 'exec', [
      '--no-tty',
      if (index != null) ...['--index', '$index'],
      service,
      ...command,
    ]);
    return ContainerExecResult(
      exitCode: result.exitCode,
      stdout: result.stdout,
      stderr: result.stderr,
      stdoutTruncated: result.stdoutTruncated,
      stderrTruncated: result.stderrTruncated,
    );
  }

  Future<({String stdout, String stderr, bool truncated})> readServiceLogs(
    ComposeProjectInput input, {
    required String path,
    required String service,
    required int tail,
    int? index,
    String? since,
  }) async {
    _validateService(service, index: index);
    if (tail < 0 || since == '' || (since?.contains('\x00') ?? false)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose logs requires a non-negative tail and a valid since cursor.',
      );
    }
    final result = await _captureService(input, path, 'logs', [
      '--no-color',
      '--timestamps',
      '--tail',
      '$tail',
      if (index != null) ...['--index', '$index'],
      if (since != null) ...['--since', since],
      service,
    ], keepTail: true);
    if (result.exitCode != 0) {
      throw GcmException(
        GcmErrorCode.internal,
        'compose logs failed (exit ${result.exitCode}).',
        hint: result.stderr.isEmpty ? result.stdout : result.stderr,
        source: 'cli',
      );
    }
    return (
      stdout: result.stdout,
      stderr: result.stderr,
      truncated: result.truncated,
    );
  }

  Future<ComposeRunResult> stopService(
    ComposeProjectInput input, {
    required String path,
    required String service,
  }) {
    _validateService(service);
    return _withManagedProject(input, path, (scope) async {
      final result = await _bridge.composeRun([
        ...scope.arguments,
        'stop',
        service,
      ]);
      return _runResult(result, 'stop');
    });
  }

  /// Builds or rebuilds Compose services (`docker compose build`).
  Future<ComposeRunResult> buildServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const <String>[],
    bool noCache = false,
    bool pull = false,
    Map<String, String> buildArgs = const <String, String>{},
    Duration? timeout,
  }) {
    for (final service in services) {
      _validateService(service);
    }
    final normalizedArgs = validateDockerKeyValueMap(
      buildArgs,
      kind: 'buildArg',
    );
    final command = <String>[
      'build',
      if (noCache) '--no-cache',
      if (pull) '--pull',
      for (final entry in normalizedArgs.entries) ...[
        '--build-arg',
        '${entry.key}=${entry.value}',
      ],
      ...services,
    ];
    final effectiveTimeout = timeout ?? const Duration(minutes: 20);
    if (path == null) {
      return _run(
        [...input.arguments, ...command],
        'build',
        timeout: effectiveTimeout,
      );
    }
    return _withManagedProject(
      input,
      path,
      (scope) async => _runResult(
        await _bridge.composeRun([
          ...scope.arguments,
          ...command,
        ], timeout: effectiveTimeout),
        'build',
      ),
    );
  }

  /// Pulls service images (`docker compose pull`).
  Future<ComposeRunResult> pullServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const <String>[],
    bool ignorePullFailures = false,
    String? policy,
    Duration? timeout,
  }) {
    for (final service in services) {
      _validateService(service);
    }
    if (policy != null && policy != 'missing' && policy != 'always') {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid compose pull policy "$policy".',
        hint: 'Allowed values: missing, always.',
      );
    }
    final command = <String>[
      'pull',
      if (ignorePullFailures) '--ignore-pull-failures',
      if (policy != null) ...['--policy', policy],
      ...services,
    ];
    final effectiveTimeout = timeout ?? const Duration(minutes: 20);
    if (path == null) {
      return _run(
        [...input.arguments, ...command],
        'pull',
        timeout: effectiveTimeout,
      );
    }
    return _withManagedProject(
      input,
      path,
      (scope) async => _runResult(
        await _bridge.composeRun([
          ...scope.arguments,
          ...command,
        ], timeout: effectiveTimeout),
        'pull',
      ),
    );
  }

  /// Restarts Compose services (`docker compose restart`).
  Future<ComposeRunResult> restartServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const <String>[],
    int? timeoutSeconds,
    bool noDeps = false,
  }) {
    for (final service in services) {
      _validateService(service);
    }
    if (timeoutSeconds != null &&
        (timeoutSeconds < 0 || timeoutSeconds > 3600)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose restart timeoutSeconds must be between 0 and 3600.',
      );
    }
    final command = <String>[
      'restart',
      if (timeoutSeconds != null) ...['--timeout', '$timeoutSeconds'],
      if (noDeps) '--no-deps',
      ...services,
    ];
    final timeout = timeoutSeconds == null
        ? null
        : Duration(seconds: max(600, timeoutSeconds + 120));
    if (path == null) {
      return _run(
        [...input.arguments, ...command],
        'restart',
        timeout: timeout,
      );
    }
    return _withManagedProject(
      input,
      path,
      (scope) async => _runResult(
        await _bridge.composeRun([
          ...scope.arguments,
          ...command,
        ], timeout: timeout),
        'restart',
      ),
    );
  }

  /// Lists Compose service containers via `docker compose ps --format json`.
  Future<List<ComposeServiceStatus>> psServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const <String>[],
    bool all = true,
  }) async {
    for (final service in services) {
      _validateService(service);
    }
    final command = <String>[
      'ps',
      if (all) '--all',
      '--no-trunc',
      '--format',
      'json',
      ...services,
    ];
    final BridgeCommandResult result;
    if (path == null) {
      await _requirePlugin();
      result = await _bridge.composeRun([
        ...input.arguments,
        ...command,
      ], timeout: const Duration(seconds: 30));
    } else {
      result = await _withManagedProject(
        input,
        path,
        (scope) => _bridge.composeRun([
          ...scope.arguments,
          ...command,
        ], timeout: const Duration(seconds: 30)),
      );
    }
    if (!result.ok) {
      throw GcmException(
        result.timedOut ? GcmErrorCode.timeout : GcmErrorCode.internal,
        'compose ps failed (exit ${result.exitCode}).',
        hint: _truncate(_combine(result)).value,
        source: 'cli',
      );
    }
    final List<Map<String, Object?>> rows;
    try {
      rows = decodeJsonLinesOrArray(result.stdout, command: 'compose ps');
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        'compose ps returned malformed JSON.',
        source: 'cli',
        cause: error,
      );
    }
    return rows.map(_parsePsRow).toList(growable: false);
  }

  static ComposeServiceStatus _parsePsRow(Map<String, Object?> row) {
    final health = row['Health'] as String?;
    final portsText = row['Ports'] as String?;
    final publishersRaw = row['Publishers'];
    final publishers = <PublishedPort>[];
    if (publishersRaw is List) {
      for (final entry in publishersRaw) {
        if (entry is! Map) continue;
        publishers.add(
          PublishedPort(
            hostAddress: entry['URL'] as String? ?? '',
            hostPort: (entry['PublishedPort'] as num?)?.toInt() ?? 0,
            containerPort: (entry['TargetPort'] as num?)?.toInt() ?? 0,
            proto: entry['Protocol'] as String? ?? 'tcp',
          ),
        );
      }
    }
    return ComposeServiceStatus(
      id: row['ID'] as String? ?? row['Id'] as String? ?? '',
      name: row['Name'] as String? ?? '',
      service: row['Service'] as String? ?? '',
      project: row['Project'] as String? ?? '',
      image: row['Image'] as String? ?? '',
      state: row['State'] as String? ?? '',
      status: row['Status'] as String? ?? '',
      health: health == null || health.isEmpty ? null : health,
      exitCode: (row['ExitCode'] as num?)?.toInt(),
      publishers: List<PublishedPort>.unmodifiable(publishers),
      portsText: portsText == null || portsText.isEmpty ? null : portsText,
    );
  }

  Future<BridgeExecResult> _captureService(
    ComposeProjectInput input,
    String path,
    String operation,
    List<String> arguments, {
    bool keepTail = false,
  }) => _withManagedProject(input, path, (scope) async {
    final result = await _bridge.composeCapture([
      ...scope.arguments,
      operation,
      ...arguments,
    ], keepTail: keepTail);
    if (result.timedOut) {
      throw GcmException(
        GcmErrorCode.timeout,
        'compose $operation timed out.',
        source: 'cli',
      );
    }
    return result;
  });

  static void _validateService(String service, {int? index}) {
    if (service.trim().isEmpty ||
        service.startsWith('-') ||
        service.contains('\x00')) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose services must be non-empty names.',
      );
    }
    if (index != null && index < 1) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose replica index must be positive.',
      );
    }
  }

  DirectoryRegistry get _registry =>
      _directoryRegistry ??
      (throw const GcmException(
        GcmErrorCode.internal,
        'Compose directory registration is unavailable.',
      ));

  Future<String> _canonicalDirectory(String path) async {
    try {
      return await _registry.canonicalPath(path);
    } on ArgumentError {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Provide an existing absolute management directory.',
      );
    } on FileSystemException catch (error) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Unable to resolve the management directory.',
        cause: error,
      );
    }
  }

  Future<ComposeRunResult> _upInDirectory(
    ComposeProjectInput input,
    String path,
    List<String> command, {
    required bool dryRun,
    String? protectedService,
  }) => _withManagedProject(input, path, (scope) async {
    if (protectedService != null) {
      return _protectedRollout(input, scope, command, protectedService);
    }
    final engine = dryRun ? null : await _containerService.readEngineId();
    final beforeNetworks = engine == null ? null : await _networkSnapshot();
    final beforeVolumes = engine == null ? null : await _volumeNames();
    final result = await _bridge.composeRun([...scope.arguments, ...command]);
    var history = const <Map<String, Object?>>[];
    if (!dryRun) {
      try {
        final after = await _registerUpContainers(scope, source: input);
        if (result.ok && beforeNetworks != null) {
          await _registerUpNetworks(scope, input, beforeNetworks, engine!);
        }
        if (result.ok && beforeVolumes != null) {
          await _registerUpVolumes(scope, input, after, beforeVolumes, engine!);
        }
        if (result.ok) history = _unverifiedRollouts(scope.containers, after);
      } catch (error) {
        final hint = _truncate(_combine(result)).value;
        throw GcmException(
          result.timedOut ? GcmErrorCode.timeout : GcmErrorCode.internal,
          'compose up exited ${result.exitCode}, but directory registration could not be verified.',
          hint: hint.isEmpty ? null : hint,
          source: result.ok ? 'registry' : 'cli',
          cause: error,
        );
      }
    }
    return _runResult(result, 'up', imageHistory: history);
  });

  Future<Map<String, Map<String, dynamic>>?> _networkSnapshot() async {
    try {
      return _decodeNetworkSnapshot(await _bridge.networkList());
    } on Object {
      // Missing network provenance does not block Compose up.
      return null;
    }
  }

  Future<Set<String>?> _volumeNames() async {
    try {
      return await readDockerVolumeNames(_runComplete);
    } on Object {
      return null;
    }
  }

  Future<void> _registerUpVolumes(
    _ManagedComposeProject scope,
    ComposeProjectInput input,
    Map<String, ContainerSnapshotInfo> after,
    Set<String> before,
    String engine,
  ) async {
    final recorded = await _collectNewComposeVolumes(
      scope,
      input,
      after,
      before,
      engine,
    );
    if (recorded.isNotEmpty &&
        await _containerService.readEngineId() == engine) {
      await _registry.registerContainers(
        scope.directory,
        const [],
        volumes: recorded,
        expectedDirectoryIdentity: scope.directoryIdentity,
      );
    }
  }

  Future<Map<String, String>> _collectNewComposeVolumes(
    _ManagedComposeProject scope,
    ComposeProjectInput input,
    Map<String, ContainerSnapshotInfo> after,
    Set<String> before,
    String engine,
  ) async {
    try {
      final names = await _volumeNames();
      if (names == null || names.every(before.contains)) return {};
      final sources = await _registry.composeSources(scope.directory);
      final config = await _trustedVolumeConfig(scope.directory, input);
      if (config == null || config['name'] != scope.project) return {};
      final found = <String, String>{};
      for (final name in names.difference(before)) {
        final row = await inspectDockerVolume(_runComplete, name);
        final identity = dockerVolumeIdentity(row, engine);
        final labels = row['Labels'];
        if (identity == null ||
            labels is! Map ||
            labels[projectLabel] != scope.project ||
            labels[composeVolumeRole] is! String) {
          continue;
        }
        final role = labels[composeVolumeRole] as String;
        if (after.entries.any((entry) {
          if (scope.containers.containsKey(entry.key) ||
              sources[entry.key]?.projectName != scope.project) {
            return false;
          }
          final live = entry.value;
          final service = live.labels[serviceLabel];
          final mounts = dockerVolumeMounts(live.rawConfiguration['docker']);
          return service != null &&
              mounts.any(
                (mount) =>
                    mount.name == name &&
                    mount.source == row['Mountpoint'] &&
                    _managedVolumeMount(
                      config,
                      service,
                      role,
                      name,
                      mount.destination,
                    ),
              );
        })) {
          found[identity] = name;
        }
      }
      return found;
    } on Object {
      // Incomplete volume provenance leaves data protected without blocking up.
      return {};
    }
  }

  Map<String, Map<String, dynamic>> _decodeNetworkSnapshot(
    BridgeCommandResult result,
  ) {
    if (!result.ok || result.outputMayBeIncomplete) {
      throw const FormatException('Network inventory unavailable');
    }
    final decoded = jsonDecode(result.stdout);
    if (decoded is! List) {
      throw const FormatException('Invalid network inventory');
    }
    final rows = <String, Map<String, dynamic>>{};
    for (final item in decoded) {
      if (item is! Map ||
          item['Id'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(item['Id'] as String) ||
          rows.containsKey(item['Id'])) {
        throw const FormatException('Invalid network identity');
      }
      rows[item['Id'] as String] = Map<String, dynamic>.from(item);
    }
    return rows;
  }

  Future<void> _registerUpNetworks(
    _ManagedComposeProject scope,
    ComposeProjectInput input,
    Map<String, Map<String, dynamic>> before,
    String engine,
  ) async {
    final after = await _networkSnapshot();
    if (after == null || after.keys.every(before.containsKey)) return;
    final Map<String, Object?> config;
    final List<ContainerSnapshotInfo> containers;
    try {
      config = await _readConfig(input, requireComplete: true);
      containers = await _containerService.readRuntimeContainers();
    } on Object {
      return;
    }
    final definitions = config['networks'];
    if (config['name'] != scope.project || definitions is! Map) return;
    final owned = await _registry.currentContainerIds(scope.directory);
    final ids = <String>[];
    for (final entry in after.entries) {
      if (before.containsKey(entry.key)) continue;
      final row = entry.value;
      final labels = row['Labels'];
      if (row['Scope'] != 'local' ||
          row['Name'] is! String ||
          ['bridge', 'host', 'none'].contains(row['Name']) ||
          labels is! Map ||
          labels[projectLabel] != scope.project ||
          labels['com.docker.compose.network'] is! String) {
        continue;
      }
      final role = labels['com.docker.compose.network'];
      final definition = definitions[role];
      if (definition is! Map ||
          definition['name'] != row['Name'] ||
          (definition.containsKey('external') &&
              definition['external'] != false)) {
        continue;
      }
      final attached = row['Containers'];
      if (attached is! Map ||
          attached.keys.any((id) => id is! String || !owned.contains(id))) {
        continue;
      }
      var verified = true;
      final observed = <String>{};
      for (final container in containers) {
        final raw = container.rawConfiguration['docker'];
        final settings = raw is Map ? raw['NetworkSettings'] : null;
        final networks = settings is Map ? settings['Networks'] : null;
        if (container.dockerId == null || networks is! Map) {
          verified = false;
          break;
        }
        for (final netEntry in networks.entries) {
          final value = netEntry.value;
          if (value is! Map || value['NetworkID'] is! String) {
            verified = false;
            break;
          }
          final networkId = value['NetworkID'] as String;
          if (networkId == entry.key ||
              (networkId.isEmpty &&
                  container.state != ContainerState.running &&
                  netEntry.key == row['Name'])) {
            observed.add(container.dockerId!);
            if (container.labels[projectLabel] != scope.project ||
                !owned.contains(container.dockerId)) {
              verified = false;
            }
          }
        }
      }
      if (verified && observed.containsAll(attached.keys)) {
        ids.add(entry.key);
      }
    }
    if (ids.isNotEmpty && await _containerService.readEngineId() == engine) {
      await _registry.registerContainers(
        scope.directory,
        const [],
        networkIds: ids,
        expectedDirectoryIdentity: scope.directoryIdentity,
      );
    }
  }

  Future<Map<String, ContainerSnapshotInfo>> _registerUpContainers(
    _ManagedComposeProject scope, {
    ComposeProjectInput? source,
    String? frozenConfig,
  }) async {
    final after = await _projectContainers(scope.project);
    final created = <String>[];
    for (final entry in after.entries) {
      if (!scope.containers.containsKey(entry.key) &&
          await _matchesWorkingDirectory(entry.value, scope.workingDirectory)) {
        created.add(entry.key);
      }
    }
    if (created.isNotEmpty) {
      await _registry.registerContainers(
        scope.directory,
        created,
        expectedDirectoryIdentity: scope.directoryIdentity,
        composeSources: {
          for (final id in created)
            if (source != null &&
                after[id]?.labels[_configFiles] ==
                    (frozenConfig ?? source.files.join(',')))
              id: ComposeProjectInput(
                files: source.files,
                envFiles: source.envFiles,
                projectName: scope.project,
              ),
        },
      );
    }
    return after;
  }

  Future<T> _withManagedProject<T>(
    ComposeProjectInput input,
    String path,
    Future<T> Function(_ManagedComposeProject) action,
  ) async {
    final directory = await _canonicalDirectory(path);
    final directoryIdentity = await _registry.directoryIdentity(directory);
    if (directoryIdentity == null) {
      throw const GcmException(GcmErrorCode.conflict, '无法核实管理目录身份。');
    }
    final workingDirectory = await _canonicalDirectory(
      File(input.files.first).parent.path,
    );
    if (directory != '/' &&
        workingDirectory != directory &&
        !workingDirectory.startsWith('$directory/')) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'The first Compose file must be in the management directory.',
      );
    }

    await _requirePlugin();
    final config = await _readConfig(input, nameOnly: true);
    final project = config['name'];
    if (project is! String || project.isEmpty) {
      throw const GcmException(
        GcmErrorCode.internal,
        'Compose did not report a project name.',
        source: 'cli',
      );
    }
    return _registry.withComposeProjectLock(project, () async {
      final before = await _projectContainers(project);
      final owners = await _registry.containerOwners();
      final ownedIds = await _registry.currentContainerIds(directory);
      if (await _registry.directoryIdentity(directory) != directoryIdentity) {
        throw const GcmException(GcmErrorCode.conflict, '管理目录身份已变更。');
      }
      for (final entry in before.entries) {
        final owner = owners[entry.key];
        final matches = owner != null
            ? owner == directory && ownedIds.contains(entry.key)
            : await _matchesWorkingDirectory(entry.value, workingDirectory);
        if (!matches) {
          throw GcmException(
            GcmErrorCode.conflict,
            'Compose project "$project" already has containers outside the selected directory scope.',
          );
        }
      }
      return action((
        project: project,
        directory: directory,
        workingDirectory: workingDirectory,
        directoryIdentity: directoryIdentity,
        arguments: [
          ...input.arguments,
          if (input.projectName == null) ...['--project-name', project],
        ],
        containers: before,
      ));
    });
  }

  Future<Map<String, ContainerSnapshotInfo>> _projectContainers(
    String project,
  ) async {
    final containers = await _containerService.readRuntimeContainers(
      labels: ['$projectLabel=$project'],
    );
    final matches = <String, ContainerSnapshotInfo>{};
    for (final container in containers) {
      if (container.labels[projectLabel] != project) continue;
      final id = container.dockerId;
      if (id == null || !RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) {
        throw const GcmException(
          GcmErrorCode.internal,
          'Unable to verify a full Docker container ID for the Compose project.',
          source: 'cli',
        );
      }
      matches[id] = container;
    }
    return matches;
  }

  Future<bool> _matchesWorkingDirectory(
    ContainerSnapshotInfo container,
    String workingDirectory,
  ) async {
    final label = container.labels[workingDirectoryLabel];
    if (label == null) return false;
    try {
      return await _registry.canonicalPath(label) == workingDirectory;
    } on ArgumentError {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  /// `docker compose down`. At least one of [file] / [projectName] is
  /// required (the plugin cannot guess the project otherwise).
  Future<ComposeRunResult> down({
    String? file,
    String? projectName,
    bool removeOrphans = false,
  }) {
    final hasFile = file != null && file.isNotEmpty;
    final hasProject = projectName != null && projectName.isNotEmpty;
    if (!hasFile && !hasProject) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'compose down requires at least one of file or projectName.',
      );
    }
    if (hasFile) _requireAbsolute(file);
    final arguments = <String>[
      if (hasFile) ...['--file', file],
      if (hasProject) ...['--project-name', projectName],
      'down',
      if (removeOrphans) '--remove-orphans',
    ];
    return _run(arguments, 'down');
  }

  static const Set<String> _imageDownBlockingReasons = <String>{
    'keep',
    'kubernetesPodImageId',
    'composeImageReference',
    'longTermRetention',
    'deletePending',
    'projectReference',
    'pausedThisRun',
    'operationPending',
  };

  static bool _isBlockingDownVolume(ResourceProtection protection) {
    if (protection.builtin || protection.incomplete) return true;
    if (protection.reasons.any(
      (reason) => reason != 'persistentData' && reason != 'containerReference',
    )) {
      return true;
    }
    return protection.retained && protection.reasons.isEmpty;
  }

  static bool _isBlockingDownImage(ResourceProtection protection) {
    if (protection.builtin) return true;
    for (final reason in protection.reasons) {
      if (_imageDownBlockingReasons.contains(reason)) return true;
      if (reason.startsWith('kubernetes') &&
          !reason.endsWith('Incomplete') &&
          !reason.endsWith('Unverified')) {
        return true;
      }
    }
    return protection.retained && protection.reasons.isEmpty;
  }

  Future<void> _guardDownProject(
    ComposeProjectInput input, {
    required String? projectName,
    required String? directory,
    required bool removeVolumes,
    required String? removeImages,
    bool holdsComposeLock = false,
  }) async {
    final projects = projectService;
    if (projects == null || (!removeVolumes && removeImages == null)) return;
    final engineId = await _containerService.readEngineId();
    if (engineId == null) {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        'Unable to verify Docker engine identity before removing Compose volumes or images.',
        hint: 'Check Docker connection and retry.',
      );
    }
    final targetProject = projectName ?? input.projectName;
    if (removeVolumes) {
      Future<Map<ResourceKey, ResourceProtection>> readVolumeProtection() =>
          projects.readResourceProtection(
            'volume',
            kubernetes: kubernetes,
            failClosed: true,
          );
      final protections = holdsComposeLock && targetProject != null
          ? await runZoned(
              readVolumeProtection,
              zoneValues: <Object, Object>{
                #gcmHeldComposeProject: targetProject,
              },
            )
          : await readVolumeProtection();
      final blocking = protections.entries
          .where((entry) => _isBlockingDownVolume(entry.value))
          .toList(growable: false);
      if (blocking.isNotEmpty) {
        final byId = <String, Map<String, dynamic>>{};
        final byName = <String, Map<String, dynamic>>{};
        final mountedVolumeNames = <String>{};
        if (targetProject != null) {
          final projectContainers = await _containerService
              .readRuntimeContainers(
                labels: <String>['$projectLabel=$targetProject'],
              );
          for (final container in projectContainers) {
            if (container.labels[projectLabel] != targetProject) continue;
            final rawMounts = container.rawConfiguration['mounts'];
            if (rawMounts is List) {
              for (final entry in rawMounts) {
                if (entry is! Map) continue;
                final type = entry['type'];
                final source = entry['source'];
                if (type is Map &&
                    type.containsKey('volume') &&
                    source is String &&
                    source.isNotEmpty) {
                  mountedVolumeNames.add(source);
                }
              }
            }
            final dockerRaw = container.rawConfiguration['docker'];
            final dockerMounts = dockerRaw is Map ? dockerRaw['Mounts'] : null;
            if (dockerMounts is List) {
              for (final entry in dockerMounts) {
                if (entry is! Map) continue;
                if (entry['Type'] == 'volume' &&
                    entry['Name'] is String &&
                    (entry['Name']! as String).isNotEmpty) {
                  mountedVolumeNames.add(entry['Name']! as String);
                }
              }
            }
          }
          final names = await _volumeNames();
          if (names != null) {
            for (final name in names) {
              try {
                final row = await inspectDockerVolume(_runComplete, name);
                byName[name] = row;
                final id = dockerVolumeIdentity(row, engineId);
                if (id != null) byId[id] = row;
              } on Object {
                // Leave missing rows unverified so the check fails closed.
              }
            }
          }
        }
        final inScope = <String>[];
        for (final entry in blocking) {
          final identity = entry.key.identity;
          final protection = entry.value;
          if (directory != null && protection.directories.contains(directory)) {
            inScope.add(identity);
            continue;
          }
          if (targetProject == null) {
            inScope.add(identity);
            continue;
          }
          final row = byId[identity] ?? byName[identity];
          final volumeName = row?['Name'] as String?;
          final mountedByProject =
              mountedVolumeNames.contains(identity) ||
              (volumeName != null && mountedVolumeNames.contains(volumeName));
          final labels = row?['Labels'];
          if (!mountedByProject &&
              labels is Map &&
              labels[projectLabel] != targetProject) {
            continue;
          }
          inScope.add(identity);
        }
        if (inScope.isNotEmpty) {
          throw GcmException(
            GcmErrorCode.conflict,
            'Protected volumes would be affected (${inScope.length}); refusing compose down --volumes.',
            hint: 'Release or delete protected volumes separately, or omit removeVolumes.',
          );
        }
      }
    }
    if (removeImages != null) {
      final protections = await projects.readResourceProtection(
        'image',
        kubernetes: kubernetes,
        failClosed: true,
      );
      final blocking = protections.entries
          .where((entry) => _isBlockingDownImage(entry.value))
          .toList(growable: false);
      if (blocking.isNotEmpty) {
        final targetIds = <String>{};
        final targetRefs = <String>{};
        var scopeVerified = false;
        if (targetProject != null) {
          final containers = await _containerService.readRuntimeContainers(
            labels: <String>['$projectLabel=$targetProject'],
          );
          for (final container in containers) {
            if (container.labels[projectLabel] != targetProject) continue;
            final imageId = _nativeImage(container);
            if (imageId != null) targetIds.add(imageId);
            if (container.image.isNotEmpty) {
              targetRefs.add(_normalizedReference(container.image));
            }
            scopeVerified = true;
          }
        }
        if (input.files.isNotEmpty) {
          var allFilesExist = true;
          for (final file in input.files) {
            if (!await File(file).exists()) {
              allFilesExist = false;
              break;
            }
          }
          if (!allFilesExist) {
            scopeVerified = false;
          } else {
            try {
              final configInput = ComposeProjectInput(
                files: input.files,
                envFiles: input.envFiles,
                profiles: const <String>['*'],
                projectName: input.projectName,
              );
              final config = await _readConfig(configInput, nameOnly: true);
              final rawName = config['name'];
              final resolvedProject = rawName is String && rawName.isNotEmpty
                  ? rawName
                  : targetProject;
              final services = config['services'];
              if (services is Map) {
                var allResolved = true;
                for (final entry in services.entries) {
                  final spec = entry.value;
                  if (spec is Map &&
                      spec['image'] is String &&
                      (spec['image']! as String).trim().isNotEmpty) {
                    final ref = spec['image']! as String;
                    if (isFullImageId(ref)) targetIds.add(ref);
                    targetRefs.add(_normalizedReference(ref));
                  } else if (resolvedProject != null &&
                      resolvedProject.isNotEmpty) {
                    targetRefs.add(
                      _normalizedReference(
                        '$resolvedProject-${entry.key}:latest',
                      ),
                    );
                  } else {
                    allResolved = false;
                  }
                }
                scopeVerified = allResolved;
              } else {
                scopeVerified = false;
              }
            } on Object {
              // Unreadable config fails closed when checking image removal scope.
              scopeVerified = false;
            }
          }
        }
        final aliasesById = <String, Set<String>>{};
        if (targetRefs.isNotEmpty) {
          try {
            for (final raw in await _bridge.imageList()) {
              final digest = raw['digest'];
              if (digest is! String || !isFullImageId(digest)) continue;
              final set = aliasesById.putIfAbsent(digest, () => <String>{});
              final reference = raw['reference'];
              if (reference is String && reference.isNotEmpty) {
                set.add(_normalizedReference(reference));
              }
              final repoDigests = raw['repoDigests'];
              if (repoDigests is List) {
                for (final item in repoDigests.whereType<String>()) {
                  set.add(_normalizedReference(item));
                }
              }
            }
          } on Object {
            scopeVerified = false;
          }
        }
        final inScope = <String>[];
        for (final entry in blocking) {
          final id = entry.key.identity;
          final protection = entry.value;
          if (!scopeVerified ||
              (directory != null &&
                  protection.directories.contains(directory)) ||
              targetIds.contains(id) ||
              (aliasesById[id]?.any(targetRefs.contains) ?? false)) {
            inScope.add(id);
          }
        }
        if (inScope.isNotEmpty) {
          throw GcmException(
            GcmErrorCode.conflict,
            'Protected or retained images would be affected (${inScope.length}); refusing compose down --rmi $removeImages.',
            hint: 'Unkeep or delete protected images separately, or omit removeImages.',
          );
        }
      }
    }
  }

  /// Stops and removes resources for [input] (`docker compose down`).
  ///
  /// [removeVolumes] defaults strictly to `false`.
  Future<ComposeRunResult> downProject(
    ComposeProjectInput input, {
    String? path,
    bool removeOrphans = false,
    bool removeVolumes = false,
    String? removeImages,
    int? timeoutSeconds,
  }) {
    if (removeImages != null &&
        removeImages != 'all' &&
        removeImages != 'local') {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid removeImages value "$removeImages".',
        hint: 'Allowed values: all, local.',
      );
    }
    if (timeoutSeconds != null &&
        (timeoutSeconds < 0 || timeoutSeconds > 3600)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose down timeoutSeconds must be between 0 and 3600.',
      );
    }
    final command = <String>[
      'down',
      if (removeOrphans) '--remove-orphans',
      if (removeVolumes) '--volumes',
      if (removeImages != null) ...['--rmi', removeImages],
      if (timeoutSeconds != null) ...['--timeout', '$timeoutSeconds'],
    ];
    final timeout = timeoutSeconds == null
        ? null
        : Duration(seconds: max(600, timeoutSeconds + 120));
    if (path == null) {
      return () async {
        await _requirePlugin();
        await _guardDownProject(
          input,
          projectName: input.projectName,
          directory: null,
          removeVolumes: removeVolumes,
          removeImages: removeImages,
        );
        return _runResult(
          await _bridge.composeRun([
            ...input.arguments,
            ...command,
          ], timeout: timeout),
          'down',
        );
      }();
    }
    return _withManagedProject(input, path, (scope) async {
      await _guardDownProject(
        input,
        projectName: scope.project,
        directory: scope.directory,
        removeVolumes: removeVolumes,
        removeImages: removeImages,
        holdsComposeLock: true,
      );
      return _runResult(
        await _bridge.composeRun([
          ...scope.arguments,
          ...command,
        ], timeout: timeout),
        'down',
      );
    });
  }

  Future<ComposeRunResult> _run(
    List<String> arguments,
    String operation, {
    Duration? timeout,
  }) async {
    await _requirePlugin();
    return _runResult(
      await _bridge.composeRun(arguments, timeout: timeout),
      operation,
    );
  }

  ComposeRunResult _runResult(
    BridgeCommandResult result,
    String operation, {
    List<Map<String, Object?>> imageHistory = const [],
  }) {
    final output = _combine(result);
    if (!result.ok) {
      throw GcmException(
        result.timedOut ? GcmErrorCode.timeout : GcmErrorCode.internal,
        'compose $operation failed (exit ${result.exitCode}).',
        hint: _truncate(output).value,
        source: 'cli',
      );
    }
    _staticSnapshotCache = null;
    onChanged?.call();
    final truncated = _truncate(output);
    return ComposeRunResult(
      exitCode: result.exitCode,
      output: truncated.value,
      truncated: truncated.truncated,
      imageHistory: imageHistory,
    );
  }

  static String _combine(BridgeCommandResult result) {
    final stdout = result.stdout.trimRight();
    final stderr = result.stderr.trimRight();
    if (stderr.isEmpty) return stdout;
    if (stdout.isEmpty) return stderr;
    return '$stdout\n$stderr';
  }

  /// Keeps the TAIL: compose errors and the final plan summary live at the
  /// end of the output.
  _Truncated _truncate(String output) {
    final bytes = output.length;
    if (bytes <= maxOutputBytes) return _Truncated(output, false);
    final kept = output.substring(bytes - maxOutputBytes);
    return _Truncated('…（前段输出已截断）\n$kept', true);
  }

  static void _requireAbsolute(String file) {
    if (file.isEmpty || !file.startsWith('/')) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'The compose file path must be absolute.',
        hint:
            'Relative paths resolve against an unspecified working '
            'directory; pass the full path, e.g. /Users/you/app/compose.yaml.',
      );
    }
  }

  static String _firstLines(String text) {
    final lines = text.trim().split('\n');
    return lines.take(3).join('\n');
  }
}

class _Truncated {
  const _Truncated(this.value, this.truncated);

  final String value;
  final bool truncated;
}

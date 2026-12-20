/// Project workflow service (T7 / issue #22).
///
/// The project label is authoritative. `ghostcontainer.toml` is a convenience
/// for resolving a directory to a prefix; unlabelled restored images fall back
/// to the `{prefix}-{name}:latest` naming convention. All runtime mutations go
/// through the shared services or the injected [ProjectCli] seam.
library;

// Public named parameters initialize private fields.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import '../bridge/container_bridge.dart';
import '../bridge/docker_container_bridge.dart';
import 'app_constants.dart';
import 'container_models.dart';
import 'container_runtime_identity.dart';
import 'container_service.dart';
import 'directory_registry.dart';
import 'errors.dart';
import 'image_deletion_audit.dart';
import 'image_models.dart';
import 'image_service.dart';
import 'kubernetes_service.dart';
import 'project_build_log_store.dart';
import 'project_cleanup.dart';
import 'resource_protection.dart';

part 'project_service_image_history.dart';
part 'project_startup_inventory.dart';

const projectLabel = 'com.ghost233.project';
const projectTestRoleLabel = 'com.ghost233.role';
const localRegistryPrefix = '127.0.0.1:5056';
const maxProjectOutputBytes = 64 * 1024;

extension ProjectDesktopProtection on ProjectService {
  Future<Map<ResourceKey, ResourceProtection>> readResourceProtection(
    String kind, {
    KubernetesService? kubernetes,
    bool failClosed = false,
  }) => _cleanup.readResourceProtection(
    directoryRegistry,
    kind,
    kubernetes,
    failClosed: failClosed,
  );

  Future<Map<String, String>> managedDirectoryStatuses() async => {
    for (final path in await registeredCleanupDirectories())
      path: await Directory(path).exists()
          ? await directoryRegistry.cleanupDirectoryStatus(
              path,
              await directoryRegistry.directoryIdentity(path),
            )
          : 'missing',
  };

  Future<
    ({
      Set<String> containerIds,
      List<ContainerSnapshotInfo> containers,
      Map<String, List<String>> namespaces,
    })
  >
  readManagedDirectoryResources(String path) async {
    final identity = await directoryRegistry.directoryIdentity(path);
    if (identity == null ||
        await directoryRegistry.cleanupDirectoryStatus(path, identity) !=
            'available') {
      throw const GcmException(GcmErrorCode.conflict, '无法核实管理目录身份。');
    }
    final ids = await directoryRegistry.currentContainerIds(path);
    final runtime = ids.isEmpty
        ? const <ContainerSnapshotInfo>[]
        : await _containerService.readRuntimeContainers();
    final namespaces = await directoryRegistry.kubernetesNamespaceRegistrations(
      path,
    );
    if (await directoryRegistry.directoryIdentity(path) != identity) {
      throw const GcmException(GcmErrorCode.conflict, '管理目录身份已变更。');
    }
    return (
      containerIds: ids,
      containers: runtime.where((row) => ids.contains(row.dockerId)).toList(),
      namespaces: namespaces,
    );
  }
}

/// Explicit management-directory registration helpers on [ProjectService].
///
/// Defined as an extension in the same library (matching
/// [ProjectDesktopProtection]) so existing `implements ProjectService` test
/// doubles remain source-compatible while callers invoke
/// `projectService.registerDirectory` / `unregisterDirectory` directly.
extension ProjectDirectoryRegistration on ProjectService {
  /// Explicitly registers an existing management directory in [directoryRegistry].
  /// Never modifies files on disk or creates/claims Docker or Kubernetes objects.
  Future<String> registerDirectory(String path) async {
    final canonical = await _cleanupDirectory(path);
    final identity = await directoryRegistry.directoryIdentity(canonical);
    if (identity == null) {
      throw const GcmException(GcmErrorCode.conflict, '无法核实管理目录身份。');
    }
    final alreadyRegistered = (await directoryRegistry.registeredDirectories())
        .contains(canonical);
    await directoryRegistry.registerImageHistoryDirectory(canonical, identity);
    if (!alreadyRegistered) _onChanged?.call();
    return canonical;
  }

  /// Removes [path]'s metadata registration from [directoryRegistry].
  /// Never deletes files on disk or Docker/Kubernetes objects.
  Future<bool> unregisterDirectory(
    String path, {
    bool forceUnverifiedLegacy = false,
  }) async {
    try {
      final removed = await directoryRegistry.unregisterDirectory(
        path,
        forceUnverifiedLegacy: forceUnverifiedLegacy,
      );
      if (removed) _onChanged?.call();
      return removed;
    } on ArgumentError catch (error) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        '请指定绝对管理目录路径。',
        cause: error,
      );
    }
  }
}

/// One-shot and streaming CLI operations required by the project workflow.
/// The production adapter is wired outside this stage; tests use a fake.
abstract class ProjectCli {
  Future<BridgeCommandResult> run(List<String> args, {Duration? timeout});

  ProjectCliProcess start(List<String> args);
}

abstract class ProjectCliProcess {
  Stream<String> get stdoutLines;
  Stream<String> get stderrLines;
  Future<int> get exitCode;

  /// Terminates the whole CLI process group in the production adapter.
  void terminate();
}

class ProjectSummary {
  const ProjectSummary({
    required this.project,
    required this.images,
    required this.containers,
    this.path,
    this.lastBuildAt,
  });

  final String project;
  final String? path;
  final List<String> images;
  final int containers;
  final DateTime? lastBuildAt;

  /// A name that only survives in historical resource records: no discovered
  /// project configuration, current image, or current container. The project
  /// remains available through the service for MCP and historical detail.
  bool get isHistoryOnly => path == null && images.isEmpty && containers == 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    if (path != null) 'path': path,
    'images': images,
    'containers': containers,
    if (lastBuildAt != null) 'lastBuildAt': lastBuildAt!.toIso8601String(),
  };
}

class ProjectImageStatus {
  const ProjectImageStatus({
    required this.reference,
    required this.inUse,
    this.sizeBytes,
    this.createdAt,
    this.digest,
    this.pushedToRegistry = false,
  });

  final String reference;
  final int? sizeBytes;
  final DateTime? createdAt;

  /// OCI index or manifest digest used only for local footprint inspection.
  /// Deliberately excluded from toJson so the MCP project schema is unchanged.
  final String? digest;
  final bool inUse;
  final bool pushedToRegistry;

  Map<String, Object?> toJson() => <String, Object?>{
    'reference': reference,
    if (sizeBytes != null) 'sizeBytes': sizeBytes,
    if (createdAt != null) 'createdAt': createdAt!.toIso8601String(),
    'inUse': inUse,
    'pushed': pushedToRegistry,
  };
}

class ProjectDetails {
  const ProjectDetails({
    required this.project,
    required this.images,
    required this.containers,
    this.path,
    this.resources = const [],
  });

  final String project;
  final String? path;
  final List<Map<String, Object?>> resources;
  final List<ProjectImageStatus> images;
  final List<ContainerSnapshotInfo> containers;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    if (path != null) 'path': path,
    'resources': resources,
    'images': images.map((image) => image.toJson()).toList(growable: false),
    'containers': containers
        .map(
          (container) => <String, Object?>{
            'id': container.id,
            'name': container.id,
            'image': container.image,
            'status': container.state.wireName,
            'labels': container.labels,
            if (container.createdAt != null)
              'createdAt': container.createdAt!.toIso8601String(),
          },
        )
        .toList(growable: false),
  };
}

class ProjectInitResult {
  const ProjectInitResult({required this.path, required this.prefix});

  final String path;
  final String prefix;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'prefix': prefix,
  };
}

class ProjectBuildResult {
  const ProjectBuildResult({
    required this.project,
    required this.image,
    required this.exitCode,
    required this.durationMs,
    this.testsPassed,
    this.output,
    this.failureLogPath,
    this.resourceTracking,
  });

  final String project;
  final String image;
  final int exitCode;
  final int durationMs;
  final bool? testsPassed;
  final String? output;
  final String? failureLogPath;
  final Map<String, Object?>? resourceTracking;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    'image': image,
    if (testsPassed != null) 'testsPassed': testsPassed,
    'exitCode': exitCode,
    'durationMs': durationMs,
    if (output != null) 'output': output,
    if (resourceTracking != null) 'resourceTracking': resourceTracking,
  };
}

class ProjectTestResult {
  const ProjectTestResult({
    required this.project,
    required this.image,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.truncated,
    required this.durationMs,
  });

  final String project;
  final String image;
  final int exitCode;
  final String stdout;
  final String stderr;
  final bool truncated;
  final int durationMs;

  bool get testsPassed => exitCode == 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    'image': image,
    'exitCode': exitCode,
    'stdout': stdout,
    'stderr': stderr,
    'truncated': truncated,
    'durationMs': durationMs,
  };
}

class ProjectPushResult {
  const ProjectPushResult({
    required this.source,
    required this.target,
    required this.sizeBytes,
  });

  final String source;
  final String target;
  final int? sizeBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    'source': source,
    'target': target,
    if (sizeBytes != null) 'sizeBytes': sizeBytes,
  };
}

class ProjectPublishResult {
  const ProjectPublishResult({
    required this.project,
    required this.pushed,
    this.retainedLocal = const [],
    this.imageDeletionAudit = const [],
  });

  final String project;
  final List<ProjectPushResult> pushed;
  final List<ProjectRetainedImage> retainedLocal;
  final List<Map<String, Object?>> imageDeletionAudit;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    'pushed': pushed.map((image) => image.toJson()).toList(growable: false),
    if (retainedLocal.isNotEmpty)
      'retainedLocal': retainedLocal.map((image) => image.toJson()).toList(),
    if (imageDeletionAudit.isNotEmpty) 'imageDeletionAudit': imageDeletionAudit,
  };
}

class ProjectRestoredImage {
  const ProjectRestoredImage({required this.reference});

  final String reference;

  Map<String, Object?> toJson() => <String, Object?>{'reference': reference};
}

class ProjectRestoreResult {
  const ProjectRestoreResult({required this.project, required this.restored});

  final String project;
  final List<ProjectRestoredImage> restored;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    'restored': restored.map((image) => image.toJson()).toList(growable: false),
  };
}

class ProjectRetainedImage {
  const ProjectRetainedImage({required this.reference, required this.reason});

  final String reference;
  final String reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'reference': reference,
    'reason': reason,
  };
}

class ProjectExternalImage {
  const ProjectExternalImage({required this.reference, required this.usedBy});

  final String reference;
  final List<String> usedBy;

  Map<String, Object?> toJson() => <String, Object?>{
    'reference': reference,
    'usedBy': usedBy,
  };
}

class ProjectDiskReport {
  const ProjectDiskReport({
    required this.beforeBytes,
    required this.afterBytes,
    required this.reclaimedBytes,
  });

  final int beforeBytes;
  final int afterBytes;
  final int reclaimedBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    'beforeBytes': beforeBytes,
    'afterBytes': afterBytes,
    'reclaimedBytes': reclaimedBytes,
  };
}

/// Shared UI/MCP report for a real or dry-run project reclaim.
class ProjectReclaimReport {
  const ProjectReclaimReport({
    required this.project,
    required this.stoppedContainers,
    required this.deletedContainers,
    required this.failedContainers,
    required this.deletedImages,
    required this.retainedImages,
    required this.skippedExternalImages,
    required this.disk,
    required this.errors,
    this.imageCandidates = const {},
    this.imageDeletionAudit = const [],
  });

  final String project;
  final List<String> stoppedContainers;
  final List<String> deletedContainers;
  final List<String> failedContainers;
  final List<String> deletedImages;
  final List<ProjectRetainedImage> retainedImages;
  final List<ProjectExternalImage> skippedExternalImages;
  final ProjectDiskReport disk;
  final List<String> errors;
  final List<Map<String, Object?>> imageDeletionAudit;

  /// The references and identities shown for deletion in a reclaim preview.
  final Map<String, String> imageCandidates;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    'containers': <String, Object?>{
      'stopped': stoppedContainers,
      'deleted': deletedContainers,
      'failed': failedContainers,
    },
    'images': <String, Object?>{
      'deleted': deletedImages,
      'retained': retainedImages
          .map((image) => image.toJson())
          .toList(growable: false),
      'skippedExternal': skippedExternalImages
          .map((image) => image.toJson())
          .toList(growable: false),
    },
    'disk': disk.toJson(),
    'errors': errors,
    'imageCandidates': imageCandidates,
    if (imageDeletionAudit.isNotEmpty) 'imageDeletionAudit': imageDeletionAudit,
  };
}

class ProjectService {
  factory ProjectService({
    required ProjectCli cli,
    required ContainerService containerService,
    required ImageService imageService,
    Iterable<String> projectPaths = const <String>[],
    String? buildLogDirectory,
    ProjectBuildLogStore? buildLogStore,
    String? resourceDirectory,
    ProjectCleanup? cleanup,
    DirectoryRegistry? directoryRegistry,
    ReadImageHistoryReplacement? readComposeImageReferences,
    ReadWorkspaceNetworkReferences? readComposeNetworkReferences,
    ReadWorkspaceVolumeReferences? readComposeVolumeReferences,
    VerifyWorkspaceVolumeSource? verifyComposeVolumeSource,
    DateTime Function()? clock,
    void Function()? onChanged,
  }) => ProjectService._(
    cli,
    containerService,
    imageService,
    projectPaths: projectPaths,
    buildLogDirectory: buildLogDirectory,
    buildLogStore: buildLogStore,
    resourceDirectory: resourceDirectory,
    cleanup: cleanup,
    directoryRegistry: directoryRegistry,
    readComposeImageReferences: readComposeImageReferences,
    readComposeNetworkReferences: readComposeNetworkReferences,
    readComposeVolumeReferences: readComposeVolumeReferences,
    verifyComposeVolumeSource: verifyComposeVolumeSource,
    clock: clock,
    onChanged: onChanged,
  );

  ProjectService._(
    this._cli,
    this._containerService,
    this._imageService, {
    Iterable<String> projectPaths = const <String>[],
    String? buildLogDirectory,
    ProjectBuildLogStore? buildLogStore,
    String? resourceDirectory,
    ProjectCleanup? cleanup,
    DirectoryRegistry? directoryRegistry,
    ReadImageHistoryReplacement? readComposeImageReferences,
    ReadWorkspaceNetworkReferences? readComposeNetworkReferences,
    ReadWorkspaceVolumeReferences? readComposeVolumeReferences,
    VerifyWorkspaceVolumeSource? verifyComposeVolumeSource,
    DateTime Function()? clock,
    void Function()? onChanged,
  }) : _directoryRegistry = directoryRegistry,
       _onChanged = onChanged,
       _projectPaths = <String>{...projectPaths},
       _cleanup =
           cleanup ??
           ProjectCleanup(
             directory:
                 resourceDirectory ??
                 (buildLogDirectory == null
                     ? _defaultBuildLogDirectory().replaceFirst(
                         RegExp(r'/build-logs$'),
                         '/project-resources',
                       )
                     : '$buildLogDirectory/project-resources'),
             containers: _containerService,
             images: _imageService,
             runWorkspaceDocker: _cli.run,
             readWorkspaceComposeImages: readComposeImageReferences,
             readWorkspaceNetworkReferences: readComposeNetworkReferences,
             readWorkspaceVolumeReferences: readComposeVolumeReferences,
             verifyWorkspaceVolumeSource: verifyComposeVolumeSource,
             clock: clock,
           ),
       _clock = clock ?? DateTime.now,
       _buildLogStore =
           buildLogStore ??
           FileProjectBuildLogStore(
             directory: buildLogDirectory ?? _defaultBuildLogDirectory(),
             clock: clock,
           );

  final DirectoryRegistry? _directoryRegistry;

  /// Directory registrations shared by clients of this management service.
  late final DirectoryRegistry directoryRegistry =
      _directoryRegistry ?? DirectoryRegistry(_defaultDirectoryRegistryFile());

  static File _defaultDirectoryRegistryFile() {
    final home = Platform.environment['HOME'];
    if (home == null || !home.startsWith('/')) {
      throw StateError(
        'An absolute HOME is required for directory registrations',
      );
    }
    return File(
      '$home/Library/Application Support/$applicationBundleId/directory-registry.json',
    );
  }

  final ProjectCli _cli;
  final ContainerService _containerService;
  final ImageService _imageService;
  final Set<String> _projectPaths;
  final ProjectBuildLogStore _buildLogStore;
  final ProjectCleanup _cleanup;
  final DateTime Function() _clock;
  final void Function()? _onChanged;
  final Map<String, DateTime> _lastBuildAt = <String, DateTime>{};
  final Set<String> _lockedProjects = <String>{};

  ProjectBuildLogStore get buildLogStore => _buildLogStore;

  static String _defaultBuildLogDirectory() {
    final home = Platform.environment['HOME'] ?? '.';
    return '$home/Library/Application Support/'
        '$applicationBundleId/build-logs';
  }

  Future<ProjectInitResult> initProject({
    required String path,
    String? prefix,
  }) async {
    if (path.trim().isEmpty) _invalid('项目路径不能为空');
    final resolvedPrefix = prefix ?? _basename(path);
    _validatePrefix(resolvedPrefix);
    final directory = Directory(path);
    await directory.create(recursive: true);
    final file = File(_join(path, 'ghostcontainer.toml'));
    if (await file.exists()) {
      throw GcmException(
        GcmErrorCode.conflict,
        '项目配置已存在：${file.path}',
        hint: '请直接编辑现有 ghostcontainer.toml，或选择新目录。',
      );
    }
    await file.writeAsString('prefix = "$resolvedPrefix"\n', flush: true);
    _projectPaths.add(path);
    return ProjectInitResult(path: path, prefix: resolvedPrefix);
  }

  Future<List<ProjectSummary>> listProjects() async {
    final containers = await _containerService.listContainers(
      const ContainerQuery(),
    );
    final tomlProjects = await _discoverTomlProjects();
    final known = <String>{
      ...tomlProjects.keys,
      ...containers.map((c) => c.labels[projectLabel]).whereType<String>(),
    };
    final images = await _imageInventory(known);
    final names = <String>{
      ...known.where(_isValidPrefix),
      ...images.map((image) => image.project),
      ...await _cleanup.projects(),
    };
    final result = <ProjectSummary>[];
    for (final name in names.toList()..sort()) {
      final projectImages =
          images
              .where((image) => image.project == name)
              .map((image) => image.info.reference)
              .toList()
            ..sort();
      result.add(
        ProjectSummary(
          project: name,
          path: tomlProjects[name],
          images: List<String>.unmodifiable(projectImages),
          containers: containers
              .where((c) => c.labels[projectLabel] == name)
              .length,
          lastBuildAt: _lastBuildAt[name],
        ),
      );
    }
    return List<ProjectSummary>.unmodifiable(result);
  }

  Future<ProjectDetails> getProject({String? project, String? path}) async {
    final resolved = await _resolveProject(project: project, path: path);
    final containers = await _containerService.listContainers(
      const ContainerQuery(),
    );
    final members = containers
        .where((c) => c.labels[projectLabel] == resolved.project)
        .toList(growable: false);
    final images = await _imageInventory(<String>{resolved.project});
    final projectImages = images
        .where((image) => image.project == resolved.project)
        .toList(growable: false);
    final resources = await _cleanup.resources(resolved.project);
    if (resolved.path == null &&
        members.isEmpty &&
        projectImages.isEmpty &&
        resources.isEmpty) {
      throw GcmException(
        GcmErrorCode.notFound,
        '项目 ${resolved.project} 不存在',
        hint: '可通过 project_list 查看项目，或用 path 初始化目录。',
      );
    }
    final pushedRepositories = images
        .map((image) => splitImageReference(image.info.reference).name)
        .where((name) => name.startsWith('$localRegistryPrefix/'))
        .toSet();
    final statuses = projectImages
        .map((record) {
          final repository = splitImageReference(record.info.reference).name;
          return ProjectImageStatus(
            reference: record.info.reference,
            sizeBytes: record.info.sizeBytes,
            createdAt: record.info.createdAt,
            digest: record.info.digest,
            inUse: containers.any((c) => c.image == record.info.reference),
            pushedToRegistry: pushedRepositories.contains(
              '$localRegistryPrefix/$repository',
            ),
          );
        })
        .toList(growable: false);
    return ProjectDetails(
      project: resolved.project,
      path: resolved.path,
      images: statuses,
      containers: members,
      resources: resources,
    );
  }

  Future<ProjectBuildResult> buildProject({
    String? project,
    String? path,
    required String name,
    String? dockerfile,
    String? context,
    Map<String, String> buildArgs = const <String, String>{},
    bool skipTests = true,
    List<String>? testCommand,
    bool noCache = false,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    _validateImageName(name);
    if (!skipTests) {
      if (testCommand == null) {
        _invalid('skipTests=false 需要显式 testCommand；MCP 请改用 project_test。');
      }
      _validateTestCommand(testCommand);
    }
    final resolved = await _resolveProject(project: project, path: path);
    final stopwatch = Stopwatch()..start();
    return _withProjectLock(resolved.project, () async {
      if (resolved.path == null && context == null && dockerfile == null) {
        _invalid(
          '项目 ${resolved.project} 没有可用的项目目录',
          hint: '请使用 path 参数定位项目目录；应用重启后可能需要重新提供。',
        );
      }
      final basePath = resolved.path ?? context ?? '.';
      final actualDockerfile = dockerfile ?? _join(basePath, 'Dockerfile');
      await _validateDockerfile(actualDockerfile);
      final image = _projectImage(resolved.project, name);
      final args = <String>[
        'build',
        '-t',
        image,
        '--label',
        '$projectLabel=${resolved.project}',
        '-f',
        actualDockerfile,
        for (final entry
            in buildArgs.entries.toList()..sort(
              (a, b) => a.key.compareTo(b.key),
            )) ...['--build-arg', '${entry.key}=${entry.value}'],
        if (noCache) '--no-cache',
        '--progress',
        'plain',
        context ?? basePath,
      ];
      var stage = 'build';
      var outputLines = <String>[];
      var failureRecorded = false;
      try {
        final priorImageId = await _imageIdBeforeBuild(image);
        final directory = await _imageBuildDirectory(path);
        final preexistingImages = directory == null
            ? null
            : await _imageIdsBeforeBuild();
        final built = await _collectProcess(
          _cli.start(args),
          onProgress: onProgress,
          cancellation: cancellation,
        );
        outputLines = built.lines;
        if (built.cancelled) throw _cancelled('项目构建已取消');
        if (built.exitCode != 0) {
          final output = _lastLines(outputLines, 50);
          failureRecorded = true;
          final logPath = await _writeBuildFailure(
            project: resolved.project,
            name: name,
            dockerfile: actualDockerfile,
            stage: stage,
            reason: 'exit code ${built.exitCode}',
            lines: outputLines,
          );
          _lastBuildAt[resolved.project] = _clock();
          return ProjectBuildResult(
            project: resolved.project,
            image: image,
            exitCode: built.exitCode,
            durationMs: stopwatch.elapsedMilliseconds,
            output: output,
            failureLogPath: logPath,
          );
        }

        bool? testsPassed;
        String? failureOutput;
        String? failureLogPath;
        if (!skipTests && testCommand != null) {
          stage = 'test';
          final tested = await _runTestProcess(
            project: resolved.project,
            image: image,
            command: testCommand,
            cancellation: cancellation,
          );
          outputLines = <String>[...outputLines, ...tested.lines];
          if (tested.cancelled) throw _cancelled('项目构建测试已取消');
          testsPassed = tested.exitCode == 0;
          if (!testsPassed) {
            failureOutput = _lastLines(outputLines, 50);
            failureRecorded = true;
            failureLogPath = await _writeBuildFailure(
              project: resolved.project,
              name: name,
              dockerfile: actualDockerfile,
              stage: stage,
              reason: 'test exit code ${tested.exitCode}',
              lines: outputLines,
            );
          }
        }
        _lastBuildAt[resolved.project] = _clock();
        final tracking = testsPassed == false
            ? null
            : await _trackBuiltImage(
                resolved.project,
                image,
                priorImageId,
                directory,
                preexistingImages,
              );
        _onChanged?.call();
        return ProjectBuildResult(
          project: resolved.project,
          image: image,
          exitCode: built.exitCode,
          durationMs: stopwatch.elapsedMilliseconds,
          testsPassed: testsPassed,
          output: failureOutput,
          failureLogPath: failureLogPath,
          resourceTracking: tracking,
        );
      } catch (error) {
        if (!failureRecorded) {
          await _writeBuildFailure(
            project: resolved.project,
            name: name,
            dockerfile: actualDockerfile,
            stage: stage,
            reason: '$error',
            lines: outputLines,
          );
        }
        if (error is GcmException) rethrow;
        throw GcmException(
          GcmErrorCode.internal,
          '项目构建失败：$error',
          cause: error,
        );
      }
    });
  }

  Future<ProjectTestResult> testProject({
    String? project,
    String? path,
    required String name,
    required List<String> command,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    _validateImageName(name);
    _validateTestCommand(command);
    final resolved = await _resolveProject(project: project, path: path);
    final stopwatch = Stopwatch()..start();
    return _withProjectLock(resolved.project, () async {
      final image = _projectImage(resolved.project, name);
      final result = await _runTestProcess(
        project: resolved.project,
        image: image,
        command: command,
        onProgress: onProgress,
        cancellation: cancellation,
      );
      if (result.cancelled) throw _cancelled('项目测试已取消');
      return ProjectTestResult(
        project: resolved.project,
        image: image,
        exitCode: result.exitCode,
        stdout: result.stdout,
        stderr: result.stderr,
        truncated: result.stdoutTruncated || result.stderrTruncated,
        durationMs: stopwatch.elapsedMilliseconds,
      );
    });
  }

  Future<Map<String, Object?>> recordProjectResource({
    String? project,
    String? path,
    required String kind,
    required String reference,
    required String purpose,
    String? taskId,
    List<String> dependsOn = const [],
    List<String> supersedes = const [],
    bool temporary = false,
    bool resultsCollected = false,
    bool? keep,
  }) async {
    if (project == null && path != null && kind == 'container') {
      final canonical = await _cleanupDirectory(path);
      final retained = await _cleanup.recordRetainedContainer(
        registry: directoryRegistry,
        path: canonical,
        id: reference,
        purpose: purpose,
        dependsOn: dependsOn,
        supersedes: supersedes,
        resultsCollected: resultsCollected,
        keep: keep,
      );
      if (retained != null) return retained;
    }
    final resolved = await _resolveProject(project: project, path: path);
    return _withProjectLock(
      resolved.project,
      () => _cleanup.record(
        project: resolved.project,
        kind: kind,
        reference: reference,
        purpose: purpose,
        taskId: taskId,
        dependsOn: dependsOn,
        supersedes: supersedes,
        temporary: temporary,
        resultsCollected: resultsCollected,
        keep: keep,
      ),
    );
  }

  Future<Map<String, Object?>> planProjectCleanup({
    String? project,
    String? path,
  }) async {
    if (project == null && path != null) {
      final scope = await _cleanupScope(path);
      Future<Map<String, Object?>> plan() => _cleanup.plan(
        scope.project,
        path: scope.path,
        registry: directoryRegistry,
      );
      return scope.project == null
          ? plan()
          : _withProjectLock(scope.project!, plan);
    }
    final resolved = await _resolveProject(project: project, path: path);
    return _withProjectLock(
      resolved.project,
      () => _cleanup.plan(resolved.project),
    );
  }

  Future<List<String>> registeredCleanupDirectories() =>
      directoryRegistry.registeredDirectories();

  Future<void>? _startupInventoryRun;
  ProjectStartupInventory _startupInventory = (
    status: 'notStarted',
    records: const [],
  );

  ProjectStartupInventory get startupInventory => _startupInventory;
  Future<void>? get startupInventoryCompletion => _startupInventoryRun;

  Future<void> startInventory({KubernetesService? kubernetes}) =>
      _startupInventoryRun ??= _runStartupInventory(kubernetes);

  /// Only visits explicitly selected directories. Aliases share one plan.
  Future<List<Map<String, Object?>>> planCleanupHistoryBatch(
    List<String> paths,
  ) async {
    if (paths.isEmpty) _invalid('请选择至少一个管理目录。');
    final selected = {
      for (final path in paths) await _cleanupHistoryPath(path),
    };
    final registered = (await registeredCleanupDirectories()).toSet();
    return [
      for (final path in selected)
        await _historyBatchDirectory(path, () async {
          if (!registered.contains(path)) {
            throw const GcmException(GcmErrorCode.notFound, '管理目录没有登记。');
          }
          final scope = await _cleanupScope(path);
          // A policy change cancels unsubmitted work from this plan.
          // Fresh manual approval can still cover safe retained containers.
          final policy = await directoryRegistry.cleanupPolicy(path);
          Future<Map<String, Object?>> plan() => _cleanup.plan(
            scope.project,
            path: path,
            registry: directoryRegistry,
            batchPolicy: policy,
          );
          return scope.project == null
              ? plan()
              : _withProjectLock(scope.project!, plan);
        }),
    ];
  }

  Future<List<Map<String, Object?>>> executeCleanupHistoryBatch(
    List<CleanupHistoryApproval> approvals, {
    required RetainedCleanupSource source,
  }) async {
    final selection = [
      for (final item in approvals)
        (
          path: item.path,
          planId: item.planId,
          approved: List<String>.of(item.approved),
        ),
    ];
    _cleanup.validateHistoryBatch(selection);
    return [
      for (final item in selection)
        await _historyBatchDirectory(item.path, () async {
          final scope = await _cleanupScope(item.path);
          Future<Map<String, Object?>> execute() => _cleanup.execute(
            project: scope.project,
            path: scope.path,
            registry: directoryRegistry,
            planId: item.planId,
            approved: item.approved,
            source: source,
            historyBatch: true,
          );
          return scope.project == null
              ? execute()
              : _withProjectLock(scope.project!, execute);
        }, planId: item.planId),
    ];
  }

  Future<Map<String, Object?>> _historyBatchDirectory(
    String path,
    Future<Map<String, Object?>> Function() action, {
    String? planId,
  }) async {
    try {
      return await action();
    } on Object catch (error) {
      return {
        'path': path,
        'planId': ?planId,
        'error': error is GcmException
            ? error.code.wireName
            : GcmErrorCode.internal.wireName,
      };
    }
  }

  Future<Map<String, Object?>> planRetainedContainerCleanup(String path) async {
    final scope = await _cleanupScope(path);
    Future<Map<String, Object?>> plan() => _cleanup.plan(
      scope.project,
      path: scope.path,
      registry: directoryRegistry,
      registeredContainersOnly: true,
    );
    return scope.project == null
        ? plan()
        : _withProjectLock(scope.project!, plan);
  }

  Future<List<RetainedCleanupRecord>> retainedCleanupRecords(
    String path, {
    String? planId,
  }) async {
    final canonical = await _cleanupHistoryPath(path);
    final records = await directoryRegistry.retainedCleanupRecords(canonical);
    return records
        .where((record) => planId == null || record.planId == planId)
        .toList()
      ..sort((a, b) {
        final time = b.time.compareTo(a.time);
        if (time != 0) return time;
        return '${a.planId}:${a.id}'.compareTo('${b.planId}:${b.id}');
      });
  }

  Future<void> setImageHistoryGlobalEnabled(bool enabled) async {
    await directoryRegistry.setImageHistoryGlobalEnabled(enabled);
    _onChanged?.call();
  }

  Future<DirectoryCleanupPolicy> setDirectoryImageHistoryEnabled(
    DirectoryCleanupPolicy selection,
    bool enabled,
  ) async {
    final policy = await directoryRegistry.setCleanupPolicy(
      selection.path,
      expectedIdentity: selection.directoryIdentity,
      imageHistoryOverride: enabled,
    );
    _onChanged?.call();
    return policy;
  }

  Future<List<Map<String, Object?>>> imageHistoryRecords(String path) async {
    final audit = _imageService.deletionAudit;
    if (audit == null) return const [];
    return audit
        .query(
          project: await _cleanupHistoryPath(path),
          source: ImageDeletionSource.automaticHistory,
          limit: 50,
          offset: 0,
        )
        .entries;
  }

  /// Presents existing audit receipts without performing a fresh resource
  /// operation. A failure in one store does not hide the other store’s rows.
  Future<({List<Map<String, Object?>> records, bool incomplete})>
  reclamationRecords() async {
    const limit = 100;
    final records = <Map<String, Object?>>[];
    var incomplete = false;
    try {
      final audit = _imageService.deletionAudit;
      if (audit == null) {
        incomplete = true;
      } else {
        records.addAll(audit.query(limit: limit, offset: 0).entries);
      }
    } on Object {
      incomplete = true;
    }
    try {
      records.addAll([
        for (final row in await directoryRegistry.retainedCleanupRecords())
          row.toJson()..remove('kubernetes'),
      ]);
    } on Object {
      incomplete = true;
    }
    records.sort(
      (a, b) =>
          DateTime.parse(b['time'] as String)
              .compareTo(DateTime.parse(a['time'] as String)),
    );
    return (records: records.take(limit).toList(), incomplete: incomplete);
  }

  Future<Map<String, Object?>> observeRetainedCleanupRecord(
    RetainedCleanupRecord record, {
    KubernetesService? kubernetes,
  }) => _cleanup.observeRetainedCleanupRecord(record, kubernetes: kubernetes);

  Future<String> _cleanupHistoryPath(String path) async {
    if (!path.startsWith('/') || path.contains('\x00')) {
      _invalid('请指定绝对管理目录。');
    }
    return await Directory(path).exists()
        ? _cleanupDirectory(path)
        : Uri.file(path).normalizePath().toFilePath();
  }

  Future<Map<String, Object?>> recheckRetainedCleanup({
    required String path,
    required String planId,
    KubernetesService? kubernetes,
  }) async {
    final canonical = await _cleanupHistoryPath(path);
    final config = File(_join(canonical, 'ghostcontainer.toml'));
    final project = await config.exists() ? await _readPrefix(canonical) : null;
    Future<Map<String, Object?>> recheck() => _cleanup.recheckRetainedCleanup(
      registry: directoryRegistry,
      path: canonical,
      project: project,
      originalPlanId: planId,
      kubernetes: kubernetes,
    );
    return project == null ? recheck() : _withProjectLock(project, recheck);
  }

  Future<DirectoryCleanupPolicy> readDirectoryCleanupPolicy(
    String path,
  ) async => directoryRegistry.cleanupPolicy(await _cleanupDirectory(path));

  Future<DirectoryCleanupPolicy> tightenDirectoryCleanupPolicy(
    String path,
    DirectoryPolicyRestriction restriction,
  ) async => directoryRegistry.tightenCleanupPolicy(
    await _cleanupDirectory(path),
    restriction,
  );

  /// Desktop settings use the verified directory selected for this edit.
  Future<DirectoryCleanupPolicy> saveDirectoryCleanupPolicy(
    DirectoryCleanupPolicy selection, {
    required bool? workspacePreauthorization,
    required bool treePreauthorization,
    required bool longTermRetention,
  }) => directoryRegistry.setCleanupPolicy(
    selection.path,
    expectedIdentity: selection.directoryIdentity,
    workspacePreauthorization:
        workspacePreauthorization != selection.workspacePreauthorization
        ? workspacePreauthorization
        : null,
    clearWorkspaceOverride:
        workspacePreauthorization == null &&
        selection.workspacePreauthorization != null,
    treePreauthorization: treePreauthorization != selection.treePreauthorization
        ? treePreauthorization
        : null,
    longTermRetention: longTermRetention != selection.longTermRetention
        ? longTermRetention
        : null,
  );

  Future<Map<String, Object?>> planWorkspaceRelease({
    required String path,
    KubernetesService? kubernetes,
    bool preauthorized = false,
  }) => _planWorkspace(path, kubernetes, null, preauthorized: preauthorized);

  Future<Map<String, Object?>> planDeepCleanup({
    required String path,
    KubernetesService? kubernetes,
  }) async {
    final scope = await _cleanupScope(path);
    if (scope.project case final project?
        when _lockedProjects.contains(project)) {
      throw const GcmException(GcmErrorCode.conflict, '当前项目仍有工作流在执行。');
    }
    return _cleanup.planDeepCleanup(
      directoryRegistry,
      scope.path,
      scope.project,
      kubernetes: kubernetes,
    );
  }

  Future<Map<String, Object?>> planWorkspacePower({
    required String path,
    required WorkspacePowerAction action,
    KubernetesService? kubernetes,
  }) => _planWorkspace(path, kubernetes, action);

  Future<Map<String, Object?>> _planWorkspace(
    String path,
    KubernetesService? kubernetes,
    WorkspacePowerAction? workspaceAction, {
    bool preauthorized = false,
  }) async {
    final scope = await _cleanupScope(path);
    if (scope.project case final project?
        when _lockedProjects.contains(project)) {
      throw const GcmException(GcmErrorCode.conflict, '当前项目仍有工作流在执行。');
    }
    return _cleanup.planWorkspaceRelease(
      directoryRegistry,
      scope.path,
      scope.project,
      kubernetes: kubernetes,
      workspaceAction: workspaceAction,
      preauthorized: preauthorized,
    );
  }

  /// Observes the directory without registering resources or issuing approval.
  Future<Map<String, Object?>> previewDirectoryCleanup({
    required String path,
    required CleanupPreviewMode mode,
    KubernetesService? kubernetes,
  }) async {
    if (!path.startsWith('/') || path.contains('\x00')) {
      _invalid('请指定绝对管理目录。');
    }
    final String canonical;
    final available = await Directory(path).exists();
    if (available) {
      canonical = await _cleanupDirectory(path);
    } else {
      canonical = Uri.file(path).normalizePath().toFilePath();
    }
    final registered = (await registeredCleanupDirectories()).contains(
      canonical,
    );
    if (!available && !registered) _invalid('管理目录不存在且没有历史登记。');
    final identity = available
        ? await directoryRegistry.directoryIdentity(canonical)
        : null;
    final status = available
        ? await directoryRegistry.cleanupDirectoryStatus(canonical, identity)
        : 'missing';
    final retained = <Map<String, Object?>>[];
    final confirmationRequired = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[];
    final unassociated = <Map<String, Object?>>[];
    await _cleanup.appendDockerCleanupPreview(
      directoryRegistry,
      canonical,
      mode,
      readKubernetesImages: kubernetes == null
          ? null
          : () => kubernetes.readImageReferences(registry: directoryRegistry),
      directoryIdentity: identity,
      directoryMissing: !available,
      retained: retained,
      confirmationRequired: confirmationRequired,
      unavailable: unavailable,
      unassociated: unassociated,
    );
    if (mode == CleanupPreviewMode.workspace && status == 'available') {
      await _cleanup.appendWorkspaceReleasePreview(
        directoryRegistry,
        canonical,
        retained,
        confirmationRequired,
        unavailable,
        readKubernetesImages: kubernetes == null
            ? null
            : () => kubernetes.readImageReferences(registry: directoryRegistry),
      );
    }
    if (kubernetes == null) {
      unavailable.add({
        'reference': 'Kubernetes',
        'reason': 'capabilityUnavailable',
        'action': 'retain',
      });
    } else if (mode == CleanupPreviewMode.workspace && status == 'available') {
      final observed = await kubernetes.assessKubernetesWorkspaceRelease(
        canonical,
      );
      retained.addAll(observed.retained);
      unavailable.addAll(observed.unavailable);
      unassociated.addAll(observed.unassociated);
      confirmationRequired.addAll([
        for (final row in observed.candidates) {...row}..remove('drainUrl'),
      ]);
    } else {
      await appendKubernetesCleanupPreview(
        kubernetes,
        directoryRegistry,
        canonical,
        mode,
        directoryIdentity: identity,
        retained: retained,
        unavailable: unavailable,
        unassociated: unassociated,
      );
    }
    return {
      'path': canonical,
      'mode': mode.name,
      'executable': false,
      'directoryStatus': status,
      'requiresApproval': true,
      'candidates': const <Map<String, Object?>>[],
      'retained': retained,
      'confirmationRequired': confirmationRequired,
      'unavailable': unavailable,
      'unassociated': unassociated,
    };
  }

  Future<Map<String, Object?>> releaseProjectResourceKeep({
    String? project,
    String? path,
    required String recordId,
  }) async {
    final resolved = await _resolveProject(project: project, path: path);
    return _withProjectLock(
      resolved.project,
      () => _cleanup.releaseKeep(project: resolved.project, recordId: recordId),
    );
  }

  Future<Map<String, Object?>> executeProjectCleanup({
    String? project,
    String? path,
    required String planId,
    required List<String> approved,
    String? confirmedVolume,
    RetainedCleanupSource source = RetainedCleanupSource.manual,
    bool preauthorized = false,
  }) async {
    if (preauthorized &&
        (path == null || project != null || confirmedVolume != null)) {
      _invalid('预授权仅用于指定目录的工作区释放。');
    }
    if (project == null && path != null) {
      final scope = await _cleanupScope(path);
      Future<Map<String, Object?>> execute() =>
          _cleanup.withWorkspaceReleaseLocks(
            directoryRegistry,
            planId,
            approved,
            () => _cleanup.execute(
              project: scope.project,
              path: scope.path,
              registry: directoryRegistry,
              planId: planId,
              approved: approved,
              confirmedVolume: confirmedVolume,
              preauthorized: preauthorized,
              source: source,
            ),
          );
      final result = await (scope.project == null
          ? execute()
          : _withProjectLock(scope.project!, execute));
      _onChanged?.call();
      return result;
    }
    final resolved = await _resolveProject(project: project, path: path);
    final result = await _withProjectLock(
      resolved.project,
      () => _cleanup.execute(
        project: resolved.project,
        planId: planId,
        approved: approved,
        confirmedVolume: confirmedVolume,
      ),
    );
    _onChanged?.call();
    return result;
  }

  Future<String> _cleanupDirectory(String path) async {
    try {
      return await directoryRegistry.canonicalPath(path);
    } on ArgumentError catch (error) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        '请指定存在的绝对管理目录。',
        cause: error,
      );
    }
  }

  Future<({String? project, String path})> _cleanupScope(String path) async {
    final canonical = await _cleanupDirectory(path);
    final config = File(_join(canonical, 'ghostcontainer.toml'));
    String? project;
    if (await config.exists()) {
      project = await _readPrefix(canonical);
    } else {
      project = await _cleanup.projectForBuildPath(canonical);
    }
    return (project: project, path: canonical);
  }

  Future<String?> _imageIdBeforeBuild(String image) async {
    try {
      return _imageService.requireImageId(await _imageService.inspect(image));
    } on GcmException {
      // An unreadable tag cannot prove replacement. The build may still run.
      return null;
    }
  }

  Future<({String path, String identity})?> _imageBuildDirectory(
    String? path,
  ) async {
    if (path == null) return null;
    try {
      final canonical = await directoryRegistry.canonicalPath(path);
      final identity = await directoryRegistry.directoryIdentity(canonical);
      return identity == null ? null : (path: canonical, identity: identity);
    } on Object {
      return null;
    }
  }

  Future<Set<String>?> _imageIdsBeforeBuild() async {
    try {
      final ids = (await _imageService.listImages())
          .map((image) => image.digest)
          .toSet();
      if (ids.any((id) => id == null || !isFullImageId(id))) return null;
      return ids.cast<String>();
    } on Object {
      return null;
    }
  }

  Future<Map<String, Object?>> _trackBuiltImage(
    String project,
    String image,
    String? priorImageId,
    ({String path, String identity})? directory,
    Set<String>? preexistingImages,
  ) async {
    try {
      final rows = await _cleanup.resources(project);
      final live = (await _imageService.listImages())
          .where((i) => i.reference == image)
          .firstOrNull;
      final imageId = live?.digest;
      if (imageId == null || !isFullImageId(imageId)) {
        return {'warning': '构建完成，但未取得镜像内容摘要；未登记或生成清理候选'};
      }
      final existing = rows.where(
        (r) => r['kind'] == 'image' && r['reference'] == image,
      );
      final current = existing
          .where((r) => r['identity'] == imageId)
          .firstOrNull;
      final created =
          current == null &&
          directory != null &&
          priorImageId != imageId &&
          preexistingImages?.contains(imageId) == false;
      if (created) {
        await directoryRegistry.registerImageHistoryDirectory(
          directory.path,
          directory.identity,
        );
      }
      final predecessor = created
          ? existing
                .where(
                  (row) =>
                      row['identity'] == priorImageId &&
                      row['buildPath'] == directory.path &&
                      row['buildDirectoryIdentity'] == directory.identity,
                )
                .firstOrNull
          : null;
      final resource =
          current ??
          await _cleanup.record(
            project: project,
            kind: 'image',
            reference: image,
            purpose: 'project_build',
            expectedImageId: imageId,
            buildDirectory: created ? directory : null,
            buildPredecessor: predecessor?['id'] as String?,
            supersedes: [
              for (final row in existing)
                if (row['identity'] == priorImageId) row['id'] as String,
            ],
          );
      return {
        'resource': resource,
        'cleanupPlan': await _cleanup.plan(project),
      };
    } on Object catch (error) {
      // Tracking cannot turn a successful runtime build into a failed build.
      return {'warning': '构建成功，但资源关系登记或清理计划生成失败：$error'};
    }
  }

  Future<ProjectPublishResult> publishProject({
    String? project,
    String? path,
    required String name,
    bool deleteLocal = false,
    String? expectedImageId,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    _validateImageName(name);
    final resolved = await _resolveProject(project: project, path: path);
    return _withProjectLock(resolved.project, () async {
      final source = _projectImage(resolved.project, name);
      final target = '$localRegistryPrefix/$source';
      final ImageInspection inspection;
      String? observedId;
      try {
        inspection = await _imageService.inspect(source);
        observedId = _imageService.requireImageId(inspection);
        if (expectedImageId != null && observedId != expectedImageId) {
          throw ImageDeletionBlocked(
            'identityChanged',
            '镜像 $source 的当前 ID 与已选择的镜像不符。',
          );
        }
      } on GcmException catch (error, stack) {
        final audit = _imageService.deletionAudit;
        if (!deleteLocal || audit == null) rethrow;
        final blocked = error is ImageDeletionBlocked;
        final status = audit.record(
          source: ImageDeletionSource.publishDeleteLocal,
          project: resolved.project,
          reference: source,
          imageId: expectedImageId ?? observedId,
          result: blocked
              ? ImageDeletionResult.retained
              : ImageDeletionResult.failed,
          reason: blocked ? error.reason : error.code.wireName,
        );
        Error.throwWithStackTrace(error.withAuditStatus(status.name), stack);
      }
      final imageId = observedId;
      var targetExisted = true;
      try {
        await _imageService.inspect(target);
      } on GcmException catch (error) {
        if (error.code != GcmErrorCode.notFound) rethrow;
        targetExisted = false;
      }
      await _runCli(<String>['image', 'tag', imageId, target]);
      try {
        final pushed = await _collectProcess(
          _cli.start(<String>['image', 'push', target]),
          onProgress: onProgress,
          cancellation: cancellation,
        );
        _ensureProcessSucceeded(pushed, '推送项目镜像');
      } on Object catch (error, stackTrace) {
        final rollback = targetExisted
            ? null
            : await _cleanupFailedPublishTag(target, imageId, resolved.project);
        if (rollback != null &&
            (error is GcmException || rollback.auditStatus != null) &&
            (rollback.issue != null || rollback.auditStatus != null)) {
          final failure = error is GcmException
              ? error
              : GcmException(GcmErrorCode.internal, '推送项目镜像失败。', cause: error);
          Error.throwWithStackTrace(
            GcmException(
              failure.code,
              failure.message,
              hint: rollback.issue == null
                  ? failure.hint
                  : [?failure.hint, rollback.issue!].join(' '),
              source: failure.source,
              cause: failure.cause,
              auditStatus: rollback.auditStatus,
            ),
            stackTrace,
          );
        }
        rethrow;
      }
      final retainedLocal = <ProjectRetainedImage>[];
      final audit = <Map<String, Object?>>[];
      if (deleteLocal) {
        // Both names are local references. Removing only the project tag would
        // retain the same content through the registry tag and release nothing.
        for (final reference in [target, source]) {
          try {
            final status = await _imageService.delete(
              reference,
              expectedImageId: imageId,
              project: resolved.project,
              source: ImageDeletionSource.publishDeleteLocal,
            );
            addImageDeletionAuditStatus(audit, reference, status?.name);
          } on ImageDeletionBlocked catch (error) {
            addImageDeletionAuditStatus(audit, reference, error.auditStatus);
            retainedLocal.add(
              ProjectRetainedImage(reference: reference, reason: error.reason),
            );
          } on GcmException catch (error, stack) {
            if (audit.any(
              (receipt) =>
                  receipt['status'] == ImageDeletionAuditStatus.failed.name,
            )) {
              Error.throwWithStackTrace(
                error.withAuditStatus(ImageDeletionAuditStatus.failed.name),
                stack,
              );
            }
            rethrow;
          }
        }
      }
      _onChanged?.call();
      return ProjectPublishResult(
        retainedLocal: List.unmodifiable(retainedLocal),
        imageDeletionAudit: List.unmodifiable(audit),
        project: resolved.project,
        pushed: <ProjectPushResult>[
          ProjectPushResult(
            source: source,
            target: target,
            sizeBytes: inspection.sizeBytes,
          ),
        ],
      );
    });
  }

  Future<({String? issue, String? auditStatus})> _cleanupFailedPublishTag(
    String target,
    String imageId,
    String project,
  ) async {
    try {
      final status = await _imageService.delete(
        target,
        expectedImageId: imageId,
        project: project,
        source: ImageDeletionSource.publishRollback,
      );
      return (
        issue: status == ImageDeletionAuditStatus.failed
            ? '已删除临时引用 $target。'
            : null,
        auditStatus: status?.name,
      );
    } on ImageDeletionBlocked catch (error) {
      return (
        issue: '临时引用 $target 已保留（${error.reason}）：${error.message}',
        auditStatus: error.auditStatus,
      );
    } on Object catch (error, stackTrace) {
      developer.log(
        'Failed to clean project publish tag $target',
        name: 'ProjectService',
        error: error,
        stackTrace: stackTrace,
      );
      return (
        issue: '清理临时引用 $target 失败：$error',
        auditStatus: error is GcmException ? error.auditStatus : null,
      );
    }
  }

  Future<ProjectRestoreResult> restoreProject({
    String? project,
    String? path,
    required String name,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    _validateImageName(name);
    final resolved = await _resolveProject(project: project, path: path);
    return _withProjectLock(resolved.project, () async {
      final reference = _projectImage(resolved.project, name);
      final remote = '$localRegistryPrefix/$reference';
      final pulled = await _collectProcess(
        _cli.start(<String>['image', 'pull', remote]),
        onProgress: onProgress,
        cancellation: cancellation,
      );
      _ensureProcessSucceeded(pulled, '拉回项目镜像');
      await _runCli(<String>['image', 'tag', remote, reference]);
      _onChanged?.call();
      return ProjectRestoreResult(
        project: resolved.project,
        restored: <ProjectRestoredImage>[
          ProjectRestoredImage(reference: reference),
        ],
      );
    });
  }

  /// Reclaims project containers first, then rechecks fresh image references.
  /// Unlabelled lookalikes are never deletion candidates for this destructive
  /// operation; the naming fallback is only for discovery/restore.
  Future<ProjectReclaimReport> reclaimProject({
    String? project,
    String? path,
    bool dryRun = false,
    bool force = true,
    Map<String, String>? approvedImages,
  }) async {
    final resolved = await _resolveProject(project: project, path: path);
    return _withProjectLock(resolved.project, () async {
      final beforeBytes = await _diskUsageBytes();
      final initialContainers = await _containerService.listContainers(
        const ContainerQuery(),
      );
      final projectContainers =
          initialContainers
              .where((c) => c.labels[projectLabel] == resolved.project)
              .toList()
            ..sort((a, b) => a.id.compareTo(b.id));
      final stopped = <String>[];
      final deleted = <String>[];
      final failed = <String>[];
      final errors = <String>[];

      void recordContainerFailure(String id, Object error) {
        if (!failed.contains(id)) failed.add(id);
        errors.add('container $id: $error');
      }

      for (final container in projectContainers) {
        if (dryRun) {
          if (!force && container.state != ContainerState.stopped) {
            recordContainerFailure(container.id, 'not stopped (force=false)');
            continue;
          }
          if (container.state != ContainerState.stopped) {
            stopped.add(container.id);
          }
          deleted.add(container.id);
          continue;
        }
        if (force && container.state != ContainerState.stopped) {
          try {
            await _containerService.stop(container.id);
            stopped.add(container.id);
          } on Object catch (error) {
            recordContainerFailure(container.id, error);
            continue;
          }
        }
        try {
          await _containerService.delete(container.id, force: force);
          deleted.add(container.id);
        } on Object catch (error) {
          recordContainerFailure(container.id, error);
        }
      }

      // This fresh read is the final authority, not the optimistic in-memory
      // activity snapshot used by the UI while writes were in flight.
      final freshContainers = dryRun
          ? initialContainers
          : await _containerService.listContainers(const ContainerQuery());
      final inventory = await _imageInventory(<String>{
        resolved.project,
      }, allowFallback: false);
      final candidates =
          inventory.where((image) => image.project == resolved.project).toList()
            ..sort((a, b) => a.info.reference.compareTo(b.info.reference));
      final deletedImages = <String>[];
      final imageCandidates = <String, String>{};
      final retained = <ProjectRetainedImage>[];
      final skippedExternal = <ProjectExternalImage>[];
      final audit = <Map<String, Object?>>[];
      void auditDecision(
        String reference,
        String? imageId,
        ImageDeletionResult result,
        String reason,
      ) {
        if (dryRun) return;
        final String normalized;
        try {
          normalized = validateImageReference(reference).reference;
        } on GcmException {
          return;
        }
        final status = _imageService.deletionAudit?.record(
          source: ImageDeletionSource.projectReclaim,
          project: resolved.project,
          reference: normalized,
          imageId: imageId,
          result: result,
          reason: reason,
        );
        addImageDeletionAuditStatus(audit, reference, status?.name);
      }

      if (approvedImages != null && !dryRun) {
        final inventoryReferences = candidates
            .map((entry) => entry.info.reference)
            .toSet();
        for (final entry in approvedImages.entries) {
          if (inventoryReferences.contains(entry.key)) continue;
          try {
            await _imageService.checkDeletion(
              entry.key,
              expectedImageId: entry.value,
              expectedProject: resolved.project,
            );
            auditDecision(
              entry.key,
              entry.value,
              ImageDeletionResult.retained,
              'identityUnknown',
            );
            retained.add(
              ProjectRetainedImage(
                reference: entry.key,
                reason: 'identityUnknown',
              ),
            );
          } on ImageDeletionBlocked catch (error) {
            auditDecision(
              entry.key,
              entry.value,
              ImageDeletionResult.retained,
              error.reason,
            );
            retained.add(
              ProjectRetainedImage(reference: entry.key, reason: error.reason),
            );
          } on Object catch (error) {
            auditDecision(
              entry.key,
              entry.value,
              ImageDeletionResult.failed,
              error is GcmException
                  ? error.code.wireName
                  : GcmErrorCode.internal.wireName,
            );
            errors.add('image ${entry.key}: $error');
          }
        }
      }
      for (final candidate in candidates) {
        final reference = candidate.info.reference;
        final imageId = candidate.info.digest;
        final projectUsers = <String>[];
        final externalUsers = <String>[];
        for (final container in freshContainers) {
          if (container.image != reference) continue;
          if (container.labels[projectLabel] == resolved.project) {
            projectUsers.add(container.id);
          } else {
            externalUsers.add(container.id);
          }
        }
        projectUsers.sort();
        externalUsers.sort();
        if (externalUsers.isNotEmpty) {
          auditDecision(
            reference,
            imageId,
            ImageDeletionResult.retained,
            'inUse.external',
          );
          skippedExternal.add(
            ProjectExternalImage(
              reference: reference,
              usedBy: List<String>.unmodifiable(externalUsers),
            ),
          );
          continue;
        }
        if (projectUsers.isNotEmpty) {
          auditDecision(
            reference,
            imageId,
            ImageDeletionResult.retained,
            'inUse.project',
          );
          retained.add(
            ProjectRetainedImage(reference: reference, reason: 'inUse.project'),
          );
          continue;
        }
        try {
          if (imageId == null) {
            throw ImageDeletionBlocked(
              'identityUnknown',
              '无法核实镜像 $reference 的完整 ID。',
            );
          }
          if (approvedImages != null && approvedImages[reference] != imageId) {
            throw ImageDeletionBlocked(
              approvedImages.containsKey(reference)
                  ? 'identityChanged'
                  : 'notApproved',
              '镜像 $reference 的当前引用和 ID 不在已确认的回收范围内。',
            );
          }
          if (dryRun) {
            await _imageService.checkDeletion(
              reference,
              expectedImageId: imageId,
              expectedProject: resolved.project,
            );
            imageCandidates[reference] = imageId;
          } else {
            final status = await _imageService.delete(
              reference,
              expectedImageId: imageId,
              expectedProject: resolved.project,
              source: ImageDeletionSource.projectReclaim,
            );
            addImageDeletionAuditStatus(audit, reference, status?.name);
          }
          deletedImages.add(reference);
        } on ImageDeletionBlocked catch (error) {
          if (error.auditStatus case final status?) {
            addImageDeletionAuditStatus(audit, reference, status);
          } else {
            auditDecision(
              reference,
              imageId,
              ImageDeletionResult.retained,
              error.reason,
            );
          }
          retained.add(
            ProjectRetainedImage(reference: reference, reason: error.reason),
          );
        } on Object catch (error) {
          if (error is GcmException && error.auditStatus != null) {
            addImageDeletionAuditStatus(audit, reference, error.auditStatus);
          } else {
            auditDecision(
              reference,
              imageId,
              ImageDeletionResult.failed,
              error is GcmException
                  ? error.code.wireName
                  : GcmErrorCode.internal.wireName,
            );
          }
          errors.add('image $reference: $error');
        }
      }

      final afterBytes = dryRun ? beforeBytes : await _diskUsageBytes();
      if (!dryRun) _onChanged?.call();
      return ProjectReclaimReport(
        project: resolved.project,
        stoppedContainers: List<String>.unmodifiable(stopped),
        deletedContainers: List<String>.unmodifiable(deleted),
        failedContainers: List<String>.unmodifiable(failed),
        deletedImages: List<String>.unmodifiable(deletedImages),
        imageCandidates: Map.unmodifiable(imageCandidates),
        retainedImages: List<ProjectRetainedImage>.unmodifiable(retained),
        skippedExternalImages: List<ProjectExternalImage>.unmodifiable(
          skippedExternal,
        ),
        disk: ProjectDiskReport(
          beforeBytes: beforeBytes,
          afterBytes: afterBytes,
          reclaimedBytes: beforeBytes > afterBytes
              ? beforeBytes - afterBytes
              : 0,
        ),
        errors: List<String>.unmodifiable(errors),
        imageDeletionAudit: List.unmodifiable(audit),
      );
    });
  }

  /// Reads the global disk snapshot without project locks or image inventory.
  Future<int?> diskUsageBytes() async {
    try {
      return await _diskUsageBytes();
    } on Object {
      return null;
    }
  }

  Future<int> _diskUsageBytes() async {
    try {
      final bytes = _readDfSizes(await _readDiskUsage());
      if (bytes == null) throw const FormatException('missing size');
      return bytes;
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        '无法解析 docker system df 的 JSON 输出。',
        source: 'cli',
        cause: error,
      );
    }
  }

  /// Uses Docker’s aggregate size for each resource type.
  Future<({int? images, int? volumes})> reclamationDiskUsage() async {
    try {
      final decoded = await _readDiskUsage();
      final rows = decoded is List ? decoded : [decoded];
      int? sizeFor(String type) {
        final matches = rows.whereType<Map>().where(
          (row) => row['Type'] == type,
        );
        if (matches.length != 1) return null;
        final raw = matches.single['Size'];
        if (raw is int) return raw >= 0 ? raw : null;
        if (raw is! String || !_diskSizePattern.hasMatch(raw)) return null;
        return DockerContainerBridge.parseSize(raw);
      }

      return (images: sizeFor('Images'), volumes: sizeFor('Local Volumes'));
    } on Object {
      return (images: null, volumes: null);
    }
  }

  static final _diskSizePattern = RegExp(
    r'^\s*\d+(?:\.\d+)?\s*(?:[KMGT]i?)?B\s*$',
    caseSensitive: false,
  );

  Future<Object?> _readDiskUsage() async {
    final result = await _runCli(<String>[
      'system',
      'df',
      '--format',
      '{{json .}}',
    ]);
    try {
      return jsonDecode(result.stdout);
    } on FormatException {
      return result.stdout.trim().split('\n').map(jsonDecode).toList();
    }
  }

  static int? _readDfSizes(Object? node) {
    if (node is List) {
      var total = 0;
      var found = false;
      for (final item in node) {
        final value = _readDfSizes(item);
        if (value != null) {
          total += value;
          found = true;
        }
      }
      return found ? total : null;
    }
    if (node is Map) {
      for (final key in const <String>[
        'Size',
        'SizeRw',
        'sizeInBytes',
        'sizeBytes',
        'size',
      ]) {
        final raw = node[key];
        final value = raw is num
            ? raw
            : num.tryParse('$raw') ?? DockerContainerBridge.parseSize('$raw');
        if (value != null && value >= 0) return value.toInt();
      }
      var total = 0;
      var found = false;
      for (final item in node.values) {
        final value = _readDfSizes(item);
        if (value != null) {
          total += value;
          found = true;
        }
      }
      return found ? total : null;
    }
    return null;
  }

  Future<BridgeCommandResult> _runCli(
    List<String> args, {
    Duration? timeout,
  }) async {
    final result = await _cli.run(args, timeout: timeout);
    if (result.timedOut && result.exitCode == -1) {
      throw GcmException(
        GcmErrorCode.timeout,
        'container ${args.join(' ')} 超时',
        hint: '运行时可能卡住；重试或检查 container CLI 日志。',
        source: 'cli',
        cause: result.combinedOutput,
      );
    }
    if (result.exitCode != 0) {
      _throwCliFailure('container ${args.join(' ')}', result.stderr);
    }
    return result;
  }

  static void _ensureProcessSucceeded(
    _CliProcessResult result,
    String operation,
  ) {
    if (result.cancelled) throw _cancelled('$operation已取消');
    if (result.exitCode != 0) {
      _throwCliFailure(operation, result.stderr);
    }
  }

  static Never _throwCliFailure(String operation, String stderr) =>
      throw GcmException(
        GcmErrorCode.internal,
        '$operation失败${stderr.trim().isEmpty ? '' : '：${stderr.trim()}'}',
        hint: '检查本地 registry、镜像引用及 container CLI 日志。',
        source: 'cli',
        cause: stderr,
      );

  Future<_CliProcessResult> _runTestProcess({
    required String project,
    required String image,
    required List<String> command,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) {
    return _collectProcess(
      _cli.start(<String>[
        'run',
        '--rm',
        '--label',
        '$projectLabel=$project',
        '--label',
        '$projectTestRoleLabel=test',
        image,
        ...command,
      ]),
      onProgress: onProgress,
      cancellation: cancellation,
    );
  }

  static Future<_CliProcessResult> _collectProcess(
    ProjectCliProcess process, {
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    final lines = ListQueue<String>();
    final stdout = _BoundedOutput();
    final stderr = _BoundedOutput();
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    var cancelled = false;
    var exited = false;
    const progressInterval = Duration(milliseconds: 100);
    Timer? progressTimer;
    String? pendingProgress;
    var progressWindowOpen = false;

    void emitProgress(String line) {
      final callback = onProgress;
      if (callback == null) return;
      if (progressWindowOpen) {
        pendingProgress = line;
        return;
      }
      callback(line);
      progressWindowOpen = true;
      progressTimer = Timer(progressInterval, () {
        progressWindowOpen = false;
        progressTimer = null;
        final pending = pendingProgress;
        if (pending != null) {
          pendingProgress = null;
          emitProgress(pending);
        }
      });
    }

    void flushProgress() {
      progressTimer?.cancel();
      progressTimer = null;
      progressWindowOpen = false;
      final pending = pendingProgress;
      pendingProgress = null;
      if (pending != null) onProgress?.call(pending);
    }

    void addLine(String line, _BoundedOutput target) {
      lines.addLast(line);
      while (lines.length > 1000) {
        lines.removeFirst();
      }
      target.addLine(line);
      emitProgress(line);
    }

    final stdoutSubscription = process.stdoutLines.listen(
      (line) => addLine(line, stdout),
      onError: (Object error, StackTrace stackTrace) {
        if (!stdoutDone.isCompleted) {
          stdoutDone.completeError(error, stackTrace);
        }
      },
      onDone: () {
        if (!stdoutDone.isCompleted) stdoutDone.complete();
      },
    );
    final stderrSubscription = process.stderrLines.listen(
      (line) => addLine(line, stderr),
      onError: (Object error, StackTrace stackTrace) {
        if (!stderrDone.isCompleted) {
          stderrDone.completeError(error, stackTrace);
        }
      },
      onDone: () {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
    );
    final cancellationSubscription = cancellation?.listen((_) {
      if (!cancelled && !exited) {
        cancelled = true;
        process.terminate();
      }
    });
    try {
      final exitCode = await process.exitCode;
      exited = true;
      await Future.wait<void>(<Future<void>>[
        stdoutDone.future,
        stderrDone.future,
      ]);
      return _CliProcessResult(
        exitCode: exitCode,
        lines: List<String>.unmodifiable(lines),
        stdout: stdout.text,
        stderr: stderr.text,
        stdoutTruncated: stdout.truncated,
        stderrTruncated: stderr.truncated,
        cancelled: cancelled,
      );
    } finally {
      flushProgress();
      await cancellationSubscription?.cancel();
      await stdoutSubscription.cancel();
      await stderrSubscription.cancel();
    }
  }

  Future<String?> _writeBuildFailure({
    required String project,
    required String name,
    required String dockerfile,
    required String stage,
    required String reason,
    required List<String> lines,
  }) async {
    try {
      return await _buildLogStore.write(
        project: project,
        imageName: name,
        dockerfile: dockerfile,
        stage: stage,
        reason: reason,
        logTail: _lastLines(lines, 1000),
      );
    } catch (_) {
      // Failure diagnostics must not replace the original build result/error.
      return null;
    }
  }

  Future<T> _withProjectLock<T>(
    String project,
    Future<T> Function() action,
  ) async {
    if (!_lockedProjects.add(project)) {
      throw GcmException(
        GcmErrorCode.conflict,
        '项目 $project 已有工作流在执行',
        hint: '同一项目的 build/test/reclaim/publish 不能并行，请稍后重试。',
      );
    }
    try {
      return await action();
    } finally {
      _lockedProjects.remove(project);
    }
  }

  static Future<void> _validateDockerfile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw GcmException(
        GcmErrorCode.notFound,
        'Dockerfile 不存在：$path',
        hint: '请检查 path、context 或 dockerfile 参数。',
      );
    }
  }

  static void _validateImageName(String name) {
    if (!_isValidPrefix(name)) {
      _invalid('非法镜像自定义名：$name', hint: '仅传名称，不要带项目、tag、digest 或 registry。');
    }
  }

  static void _validateTestCommand(List<String> command) {
    if (command.isEmpty) _invalid('project_test 必须显式提供 command');
  }

  static String _projectImage(String project, String name) =>
      '$project-$name:latest';

  static GcmException _cancelled(String message) =>
      GcmException(GcmErrorCode.internal, message, hint: 'CLI 进程已终止，可稍后重试。');

  static String _lastLines(List<String> lines, int limit) {
    if (lines.isEmpty) return '';
    final start = lines.length > limit ? lines.length - limit : 0;
    return '${lines.sublist(start).join('\n')}\n';
  }

  // Discovery helpers remain below; workflow operations all use the same
  // label-authoritative project resolution.

  Future<({String project, String? path})> _resolveProject({
    String? project,
    String? path,
  }) async {
    if ((project == null) == (path == null)) {
      _invalid('project 与 path 必须且只能提供一项');
    }
    if (path != null) {
      final prefix = await _readPrefix(path);
      return (project: prefix, path: path);
    }
    _validatePrefix(project!);
    final discovered = await _discoverTomlProjects();
    return (project: project, path: discovered[project]);
  }

  Future<Map<String, String>> _discoverTomlProjects() async {
    final candidates = <String>{};
    for (final root in _projectPaths) {
      final rootFile = File(_join(root, 'ghostcontainer.toml'));
      if (await rootFile.exists()) candidates.add(root);
      final directory = Directory(root);
      if (!await directory.exists()) continue;
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! Directory) continue;
        if (await File(_join(entity.path, 'ghostcontainer.toml')).exists()) {
          candidates.add(entity.path);
        }
      }
    }
    final result = <String, String>{};
    for (final path in candidates.toList()..sort()) {
      try {
        final prefix = await _readPrefix(path);
        result.putIfAbsent(prefix, () => path);
      } on GcmException {
        // Discovery is best-effort; an explicit path still reports bad TOML.
      }
    }
    return result;
  }

  Future<String> _readPrefix(String path) async {
    final file = File(_join(path, 'ghostcontainer.toml'));
    final String source;
    try {
      source = await file.readAsString();
    } on FileSystemException catch (error) {
      throw GcmException(
        GcmErrorCode.notFound,
        '项目配置不存在：${file.path}',
        hint: '先运行 project_init，或改用显式 project 参数。',
        cause: error,
      );
    }
    String? prefix;
    for (final rawLine in source.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final match = RegExp(r'^prefix\s*=\s*"([^"]*)"$').firstMatch(line);
      if (match == null || prefix != null) {
        _invalid('ghostcontainer.toml 只允许一个 prefix 字段：${file.path}');
      }
      prefix = match[1];
    }
    if (prefix == null) _invalid('ghostcontainer.toml 缺少 prefix：${file.path}');
    _validatePrefix(prefix);
    return prefix;
  }

  Future<List<_ProjectImageRecord>> _imageInventory(
    Set<String> knownProjects, {
    bool allowFallback = true,
  }) async {
    final images = await _imageService.listImages();
    final result = <_ProjectImageRecord>[];
    for (final image in images) {
      var labels = const <String, String>{};
      if (!image.isDangling && _canInspectImageReference(image.reference)) {
        // Inspecting an untagged image by name would resolve the wrong tag.
        labels = (await _imageService.inspect(image.reference)).labels;
      }
      final labelProject = labels[projectLabel];
      final project = labelProject != null
          ? (_isValidPrefix(labelProject) ? labelProject : null)
          : allowFallback
          ? _fallbackProject(image.reference, knownProjects)
          : null;
      if (project == null) continue;
      result.add(_ProjectImageRecord(info: image, project: project));
    }
    return result;
  }

  bool _canInspectImageReference(String reference) {
    if (reference.contains('@')) return false;
    try {
      validateImageReference(reference);
      return true;
    } on GcmException catch (error) {
      // Runtime-only digest/invalid references cannot use the user-input
      // inspect seam. Treat them as unlabelled instead of failing inventory.
      if (error.code == GcmErrorCode.invalidArgument) return false;
      rethrow;
    }
  }

  String? _fallbackProject(String reference, Set<String> knownProjects) {
    final nameWithRegistry = splitImageReference(reference).name;
    final name = nameWithRegistry.split('/').last;
    final known = knownProjects.where(_isValidPrefix).toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final project in known) {
      if (name.startsWith('$project-') && name.length > project.length + 1) {
        return project;
      }
    }
    // Unlabelled restored images have no separate project registry. The first
    // separator is a bounded discovery heuristic; an explicit project always
    // uses the full longest-prefix check above.
    final separator = name.indexOf('-');
    if (separator <= 0 || separator == name.length - 1) return null;
    final candidate = name.substring(0, separator);
    return _isValidPrefix(candidate) ? candidate : null;
  }

  static bool _isValidPrefix(String value) =>
      RegExp(r'^[a-z0-9][a-z0-9.-]{0,126}$').hasMatch(value);

  static void _validatePrefix(String value) {
    if (!_isValidPrefix(value)) {
      _invalid('非法项目 prefix：$value', hint: '须匹配 [a-z0-9][a-z0-9.-]{0,126}。');
    }
  }

  static Never _invalid(String message, {String? hint}) =>
      throw GcmException(GcmErrorCode.invalidArgument, message, hint: hint);

  static String _basename(String path) {
    final trimmed = path.replaceAll(RegExp(r'/+$'), '');
    return trimmed.split('/').last;
  }

  static String _join(String root, String child) => child.startsWith('/')
      ? child
      : '${root.replaceAll(RegExp(r"/+$"), '')}/$child';
}

class _ProjectImageRecord {
  const _ProjectImageRecord({required this.info, required this.project});

  final ImageInfo info;
  final String project;
}

class _CliProcessResult {
  const _CliProcessResult({
    required this.exitCode,
    required this.lines,
    required this.stdout,
    required this.stderr,
    required this.stdoutTruncated,
    required this.stderrTruncated,
    required this.cancelled,
  });

  final int exitCode;
  final List<String> lines;
  final String stdout;
  final String stderr;
  final bool stdoutTruncated;
  final bool stderrTruncated;
  final bool cancelled;
}

class _BoundedOutput {
  static const _limit = maxProjectOutputBytes;

  final BytesBuilder _bytes = BytesBuilder(copy: false);
  var _totalBytes = 0;

  void addLine(String line) {
    _addBytes(utf8.encode(line));
    _addBytes(utf8.encode('\n'));
  }

  void _addBytes(List<int> bytes) {
    _totalBytes += bytes.length;
    final remaining = _limit - _bytes.length;
    if (remaining <= 0) return;
    _bytes.add(bytes.length <= remaining ? bytes : bytes.sublist(0, remaining));
  }

  bool get truncated => _totalBytes > _limit;

  String get text => utf8.decode(_bytes.takeBytes(), allowMalformed: true);
}

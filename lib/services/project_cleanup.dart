/// Persistent project resource relationships and approval-bound cleanup.
library;

// Named public dependencies mirror the other service constructors.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../bridge/container_bridge.dart' show BridgeCommandResult;
import 'compose_project_input.dart';
import 'container_models.dart';
import 'container_runtime_identity.dart';
import 'container_service.dart';
import 'directory_registry.dart';
import 'docker_volume_identity.dart';
import 'errors.dart';
import 'image_deletion_audit.dart';
import 'image_models.dart';
import 'image_service.dart';
import 'kubernetes_service.dart'
    show
        KubernetesImageReferenceInventory,
        KubernetesDeepCleanup,
        KubernetesImageReferences,
        KubernetesService,
        KubernetesWorkspaceReleaseReport,
        KubernetesWorkspacePower,
        KubernetesWorkspaceRelease;
import 'resource_protection.dart';
import 'system_parser.dart';
import 'workspace_drain.dart';

part 'directory_cleanup_preview.dart';
part 'project_image_history.dart';
part 'workspace_release.dart';
part 'workspace_release_images.dart';
part 'workspace_release_networks.dart';
part 'workspace_pause.dart';
part 'deep_cleanup.dart';
part 'docker_deep_cleanup.dart';
part 'resource_protection_inventory.dart';

const _projectLabel = 'com.ghost233.project';

enum CleanupPreviewMode { history, workspace, deep }

enum WorkspacePowerAction { pause, resume }

typedef ReadWorkspaceNetworkReferences = Future<List<String>?> Function(
  String path,
  String project,
  String network,
);

typedef CleanupHistoryApproval = ({
  String path,
  String planId,
  List<String> approved,
});

class _Resource {
  _Resource(this.data);
  final Map<String, Object?> data;
  String get id => data['id'] as String;
  String get project => data['project'] as String;
  String get kind => data['kind'] as String;
  String get reference => data['reference'] as String;
  String get identity => data['identity'] as String;
  List<String> links(String key) => (data[key] as List).cast<String>();
}

class _CleanupPlan {
  _CleanupPlan(
    this.project,
    this.path,
    this.expiresAt,
    this.candidates, {
    required this.requestedPath,
    required this.directoryIdentity,
    this.originalPlanId,
    this.batchPolicy,
    this.workspaceRelease = false,
    this.workspaceAuthorization,
    this.deepCleanup = false,
    this.workspaceAction,
    this.workspaceEngineId,
    this.workspaceKubernetes,
  });
  final bool workspaceRelease;
  final DirectoryCleanupPolicy? workspaceAuthorization;
  final bool deepCleanup;
  final WorkspacePowerAction? workspaceAction;
  final String? workspaceEngineId;
  final KubernetesService? workspaceKubernetes;
  final String? originalPlanId;
  final DirectoryCleanupPolicy? batchPolicy;
  final String? requestedPath;
  final String? directoryIdentity;
  final String? project;
  final String? path;
  final DateTime expiresAt;
  final Map<String, _Resource> candidates;
}

/// One shared instance serializes relationship writes and cleanup execution.
/// Runtime state remains authoritative; records describe intent, not liveness.
class ProjectCleanup {
  ProjectCleanup({
    this.directory,
    required ContainerService containers,
    required ImageService images,
    Future<BridgeCommandResult> Function(List<String>)? runWorkspaceDocker,
    ReadImageHistoryReplacement? readWorkspaceComposeImages,
    ReadWorkspaceNetworkReferences? readWorkspaceNetworkReferences,
    ReadWorkspaceVolumeReferences? readWorkspaceVolumeReferences,
    VerifyWorkspaceVolumeSource? verifyWorkspaceVolumeSource,
    DateTime Function()? clock,
  }) : _containers = containers,
       _images = images,
       _runWorkspaceDocker = runWorkspaceDocker,
       _readWorkspaceComposeImages = readWorkspaceComposeImages,
       _readWorkspaceNetworkReferences = readWorkspaceNetworkReferences,
       _readWorkspaceVolumeReferences = readWorkspaceVolumeReferences,
       _verifyWorkspaceVolumeSource = verifyWorkspaceVolumeSource,
       _clock = clock ?? DateTime.now {
    _images.bindImageRetention(_imageRetention);
  }

  /// Null selects an isolated in-memory store for UI tests.
  final String? directory;
  final Map<String, List<_Resource>> _memory = {};
  final ContainerService _containers;
  final ImageService _images;
  final Future<BridgeCommandResult> Function(List<String>)? _runWorkspaceDocker;
  final ReadImageHistoryReplacement? _readWorkspaceComposeImages;
  final ReadWorkspaceNetworkReferences? _readWorkspaceNetworkReferences;
  final ReadWorkspaceVolumeReferences? _readWorkspaceVolumeReferences;
  final VerifyWorkspaceVolumeSource? _verifyWorkspaceVolumeSource;
  final DateTime Function() _clock;
  final Map<String, _CleanupPlan> _plans = {};
  final Map<String, Map<String, _PausedWorkspaceResource>> _pausedWorkspaces =
      {};
  Future<void> _tail = Future<void>.value();

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  static void _project(String project) {
    if (!RegExp(r'^[a-z0-9][a-z0-9.-]{0,126}$').hasMatch(project)) {
      throw const GcmException(GcmErrorCode.invalidArgument, '非法项目名');
    }
  }

  static String _token() => List.generate(
    16,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<List<_Resource>> _read(String project) async {
    _project(project);
    if (directory == null) return [...?_memory[project]];
    final file = File('$directory/$project.json');
    if (!await file.exists()) return [];
    final rows = jsonDecode(await file.readAsString()) as List;
    final records = rows.map((row) {
      final data = (row as Map).cast<String, Object?>();
      if (data['project'] != project ||
          data['id'] is! String ||
          !['image', 'container'].contains(data['kind']) ||
          data['reference'] is! String ||
          data['identity'] is! String ||
          data['purpose'] is! String ||
          data['keep'] is! bool ||
          data['temporary'] is! bool ||
          data['resultsCollected'] is! bool) {
        throw const FormatException('Invalid project resource record');
      }
      for (final key in ['dependsOn', 'supersedes']) {
        if (data[key] is! List ||
            (data[key] as List).any((v) => v is! String)) {
          throw const FormatException('Invalid project resource relationships');
        }
      }
      if (data.containsKey('buildPath') !=
              data.containsKey('buildDirectoryIdentity') ||
          (data.containsKey('buildPath') &&
              (data['kind'] != 'image' ||
                  data['buildPath'] is! String ||
                  !(data['buildPath'] as String).startsWith('/') ||
                  data['buildDirectoryIdentity'] is! String ||
                  !isFullImageId(data['identity'] as String))) ||
          (data.containsKey('buildPredecessor') &&
              (!data.containsKey('buildPath') ||
                  data['buildPredecessor'] is! String))) {
        throw const FormatException('Invalid built image provenance');
      }
      return _Resource(data);
    }).toList();
    if (records.map((r) => r.id).toSet().length != records.length) {
      throw const FormatException('Duplicate project resource id');
    }
    return records;
  }

  Future<List<_Resource>> _all() async {
    if (directory == null) {
      return _memory.values.expand((rows) => rows).toList();
    }
    final dir = Directory(directory!);
    final List<FileSystemEntity> entries;
    try {
      entries = await dir.list(followLinks: false).toList();
    } on FileSystemException catch (error) {
      // Directory.exists also returns false for a path occupied by a file.
      final code = error.osError?.errorCode;
      final missing = code == 2 || (Platform.isWindows && code == 3);
      if (missing &&
          await FileSystemEntity.type(dir.path, followLinks: false) ==
              FileSystemEntityType.notFound) {
        return [];
      }
      throw GcmException(
        GcmErrorCode.internal,
        '无法读取项目资源保留库：${dir.path}',
        cause: error,
      );
    }
    final result = <_Resource>[];
    for (final file in entries) {
      if (file is File && file.path.endsWith('.json')) {
        final name = file.uri.pathSegments.last;
        result.addAll(await _read(name.substring(0, name.length - 5)));
      }
    }
    return result;
  }

  Future<void> _write(String project, List<_Resource> records) async {
    if (directory == null) {
      _memory[project] = [...records];
      return;
    }
    await Directory(directory!).create(recursive: true);
    final target = '$directory/$project.json';
    final temporary = File('$target.tmp');
    await temporary.writeAsString(
      jsonEncode(records.map((r) => r.data).toList()),
      flush: true,
    );
    await temporary.rename(target);
  }

  Future<Set<String>> projects() =>
      _serial(() async => (await _all()).map((r) => r.project).toSet());

  Future<List<Map<String, Object?>>> resources(String project) => _serial(
    () async =>
        (await _read(project))
            .map((r) => Map<String, Object?>.from(r.data))
            .toList(),
  );

  Future<String?> projectForBuildPath(String path) => _serial(() async {
    final records = await _all();
    final matches = {
      for (final row in records)
        if (row.kind == 'image' && row.data['buildPath'] == path) row.project,
    };
    return matches.singleOrNull;
  });

  static bool _keepsImage(List<_Resource> records, String imageId) =>
      records.any(
        (row) =>
            row.kind == 'image' &&
            row.identity == imageId &&
            row.data['keep'] == true,
      );

  Future<({bool keep, String? project})> _imageRetention(
    String reference,
    String imageId,
  ) async {
    final records = await _all();
    final exact = <String>{};
    final projects = <String>{};
    for (final row in records) {
      if (row.kind != 'image' || row.identity != imageId) continue;
      projects.add(row.project);
      if (row.reference == reference) exact.add(row.project);
    }
    final owners = exact.isEmpty ? projects : exact;
    return (
      keep: _keepsImage(records, imageId),
      project: owners.length == 1 ? owners.single : null,
    );
  }

  /// Change only the identified record, even if its tag now points elsewhere.
  Future<Map<String, Object?>> releaseKeep({
    required String project,
    required String recordId,
  }) => _serial(
    () => _images.serializeImageRetention(() async {
      final rows = await _read(project);
      final row = rows.where((row) => row.id == recordId).firstOrNull;
      if (row == null) {
        throw const GcmException(GcmErrorCode.notFound, '该项目没有此资源记录。');
      }
      final data = {...row.data, 'keep': false};
      if (row.data['keep'] == true) {
        rows[rows.indexOf(row)] = _Resource(data);
        await _write(project, rows);
      }
      return Map<String, Object?>.from(data);
    }),
  );

  /// Explicit registration also adopts unlabelled resources. A conflicting
  /// project label is rejected; inferred names never grant cleanup permission.
  Future<Map<String, Object?>> record({
    required String project,
    required String kind,
    required String reference,
    required String purpose,
    String? taskId,
    List<String> dependsOn = const [],
    List<String> supersedes = const [],
    bool temporary = false,
    bool resultsCollected = false,
    bool? keep,
    String? expectedImageId,
    ({String path, String identity})? buildDirectory,
    String? buildPredecessor,
  }) => _serial(
    () => _images.serializeImageRetention(() async {
      _project(project);
      if (!['container', 'image'].contains(kind) || purpose.trim().isEmpty) {
        throw const GcmException(GcmErrorCode.invalidArgument, '需要合法资源类型和非空用途');
      }
      final rows = await _read(project);
      final all = await _all();
      final linked = <String>{...dependsOn, ...supersedes};
      for (final id in linked) {
        final matches = all.where((r) => r.id == id).toList();
        if (matches.length != 1 ||
            (supersedes.contains(id) &&
                (matches.single.project != project ||
                    matches.single.kind != kind))) {
          throw const GcmException(
            GcmErrorCode.invalidArgument,
            '关系目标不存在或不属于本项目同类资源',
          );
        }
      }
      String identity;
      String? owner;
      Map<String, Object?>? usesImage;
      final dependencies = dependsOn.toSet();
      if (kind == 'image') {
        final normalized = validateImageReference(reference).reference;
        if (normalized != reference) {
          throw const GcmException(
            GcmErrorCode.invalidArgument,
            '请使用完整 name:tag、摘要引用或镜像 ID。',
          );
        }
        final inspection = await _images.inspect(normalized);
        identity = _images.requireImageId(inspection);
        owner = inspection.labels[_projectLabel];
        if (expectedImageId != null && identity != expectedImageId) {
          throw const GcmException(GcmErrorCode.conflict, '构建镜像身份已改变。');
        }
      } else {
        final container = await _containers.inspect(reference);
        if (container.createdAt == null) {
          throw const GcmException(GcmErrorCode.conflict, '容器缺少创建时间，无法绑定资源身份');
        }
        identity = container.createdAt!.toUtc().toIso8601String();
        owner = container.labels[_projectLabel];
        final raw = container.rawConfiguration['image'];
        final descriptor = raw is Map ? raw['descriptor'] : null;
        final digest = descriptor is Map ? descriptor['digest'] : null;
        usesImage = {
          'reference': container.image,
          if (digest is String) 'digest': digest,
        };
        if (digest is String) {
          dependencies.addAll(
            all
                .where((r) => r.kind == 'image' && r.identity == digest)
                .map((r) => r.id),
          );
          linked.addAll(dependencies);
        }
      }
      if (owner != null && owner != project) {
        throw const GcmException(GcmErrorCode.conflict, '资源已属于其他项目');
      }
      if (all.any(
        (r) =>
            r.kind == kind &&
            r.identity == identity &&
            r.reference == reference &&
            r.project != project,
      )) {
        throw const GcmException(GcmErrorCode.conflict, '资源已登记到其他项目');
      }
      final existing = rows
          .where(
            (r) =>
                r.kind == kind &&
                r.reference == reference &&
                r.identity == identity,
          )
          .firstOrNull;
      final id = existing?.id ?? _token();
      if (linked.contains(id)) {
        throw const GcmException(GcmErrorCode.invalidArgument, '资源不能依赖或替代自身');
      }
      // Edges point to existing records. Reject cycles on updates as well.
      bool reaches(String next, Set<String> visited) {
        if (next == id) return true;
        if (!visited.add(next)) return false;
        final row = all.where((r) => r.id == next).firstOrNull;
        return row != null &&
            [
              ...row.links('dependsOn'),
              ...row.links('supersedes'),
            ].any((link) => reaches(link, visited));
      }

      if (linked.any((link) => reaches(link, {}))) {
        throw const GcmException(GcmErrorCode.invalidArgument, '资源关系形成循环');
      }
      final data = <String, Object?>{
        'id': id,
        'project': project,
        'kind': kind,
        'reference': reference,
        'identity': identity,
        'purpose': purpose,
        'taskId': ?taskId,
        'dependsOn': dependencies.toList(),
        'usesImage': ?usesImage,
        'supersedes': supersedes.toSet().toList(),
        'temporary': temporary,
        'resultsCollected': resultsCollected,
        'keep': keep ?? existing?.data['keep'] ?? false,
        'buildPath': ?(existing?.data['buildPath'] ?? buildDirectory?.path),
        'buildDirectoryIdentity':
            ?(existing?.data['buildDirectoryIdentity'] ??
            buildDirectory?.identity),
        'buildPredecessor':
            ?(existing?.data['buildPredecessor'] ?? buildPredecessor),
      };
      rows.removeWhere((r) => r.id == id);
      rows.add(_Resource(data));
      await _write(project, rows);
      return Map<String, Object?>.from(data);
    }),
  );

  Future<String?> _retention(_Resource row, List<_Resource> all) async {
    if (row.data['keep'] == true) return 'keep';
    if (row.kind == 'image' && _keepsImage(all, row.identity)) return 'keep';
    if (row.data['temporary'] == true && row.data['resultsCollected'] != true) {
      return 'resultsPending';
    }
    var superseded = false;
    for (final replacement in all.where(
      (r) => r.project == row.project && r.links('supersedes').contains(row.id),
    )) {
      if (replacement.kind == 'image') {
        superseded = (await _images.listImages()).any(
          (i) =>
              i.reference == replacement.reference &&
              i.digest == replacement.identity,
        );
      } else {
        superseded = (await _containers.listContainers(const ContainerQuery()))
            .any(
              (c) =>
                  c.id == replacement.reference &&
                  c.createdAt?.toUtc().toIso8601String() ==
                      replacement.identity,
            );
      }
      if (superseded) break;
    }
    if (!superseded &&
        !(row.data['temporary'] == true &&
            row.data['resultsCollected'] == true)) {
      return 'notSuperseded';
    }
    if (row.kind == 'container') {
      final containers = await _containers.listContainers(
        const ContainerQuery(),
      );
      final live = containers.where((c) => c.id == row.reference).firstOrNull;
      if (live == null) return 'missing';
      if (live.createdAt?.toUtc().toIso8601String() != row.identity) {
        return 'identityChanged';
      }
      if (live.labels[_projectLabel] != null &&
          live.labels[_projectLabel] != row.project) {
        return 'ownerChanged';
      }
      if (live.state != ContainerState.stopped) return live.state.wireName;
    } else {
      final ImageInspection inspection;
      try {
        inspection = await _images.inspect(row.reference);
        if (_images.requireImageId(inspection) != row.identity) {
          return 'identityChanged';
        }
      } on ImageDeletionBlocked catch (error) {
        return error.reason;
      } on GcmException catch (error) {
        if (error.code != GcmErrorCode.notFound) rethrow;
        return 'identityUnknown';
      }
      if (inspection.labels[_projectLabel] case final String owner
          when owner != row.project) {
        return 'ownerChanged';
      }
    }
    if (all.any(
      (r) => r.id != row.id && r.links('dependsOn').contains(row.id),
    )) {
      return 'dependency';
    }
    return null;
  }

  static _Resource _directoryResource(String path, RetainedContainer row) =>
      _Resource({
        ...row.toJson(),
        'resultsCollected': row.collectedExit != null,
        'id': row.id,
        'identity': row.id,
        'kind': 'container',
        'path': path,
        'reference': row.name,
        'taskId': row.name,
        'temporary': true,
      });

  Future<Map<String, Object?>> observeRetainedCleanupRecord(
    RetainedCleanupRecord record, {
    bool includeProgress = false,
    Future<List<ContainerSnapshotInfo>> Function()? readInventory,
    KubernetesService? kubernetes,
  }) async {
    final data = record.toJson();
    if (record.volumeTarget case final target?) {
      final outcome = await _observeDeepVolume(target, kubernetes);
      return {
        ...data,
        'observation': outcome['observation'],
        if (outcome['progress'] case final String progress)
          'progress': progress,
        'volumeResult': outcome,
      };
    }
    if (!record.outcome.status.needsReadback) return data;
    if (record.kubernetesTarget case final target?) {
      final observed = await kubernetes?.observeKubernetesWorkspaceRelease(
        target,
      );
      return {
        ...data,
        ...?observed,
        if (observed == null) ...{
          'observation': 'unavailable',
          'progress': 'unavailable',
        },
      };
    }
    try {
      if (record.workspaceKind != null) {
        final engine = record.engineId;
        if (engine == null || await _containers.readEngineId() != engine) {
          throw const FormatException('Docker engine changed');
        }
      }
      if (record.workspaceKind == 'network' ||
          record.workspaceKind == 'image') {
        final present = await _workspaceDependencyPresent(record);
        if (await _containers.readEngineId() != record.engineId) {
          throw const FormatException('Docker engine changed');
        }
        data['observation'] = present ? 'present' : 'absent';
        if (includeProgress) {
          data['progress'] = present ? 'submissionUnverified' : 'alreadyAbsent';
        }
        return data;
      }
      final live = await _containers.inspectForCleanup(
        record.id,
        readInventory: readInventory,
      );
      if (record.workspaceKind != null &&
          await _containers.readEngineId() != record.engineId) {
        throw const FormatException('Docker engine changed');
      }
      data['observation'] = switch (live) {
        null => 'absent',
        _ when live.dockerId == record.id => 'present',
        _ => 'unavailable',
      };
      if (includeProgress) {
        final docker = live?.rawConfiguration['docker'];
        final state = docker is Map ? docker['State'] : null;
        data['progress'] = switch (data['observation']) {
          'absent' => 'alreadyAbsent',
          'present' when state is Map && state['Status'] == 'removing' =>
            'deleting',
          'present' when record.outcome.reason == 'stillPresent' => 'accepted',
          'present' => 'submissionUnverified',
          _ => 'unavailable',
        };
      }
    } on Object {
      data['observation'] = 'unavailable';
      if (includeProgress) data['progress'] = 'unavailable';
    }
    return data;
  }

  Future<Map<String, Object?>> reconcileRetainedCleanup(
    DirectoryRegistry registry,
    RetainedCleanupRecord record, {
    Future<List<ContainerSnapshotInfo>> Function()? readInventory,
    Future<String?> Function()? readEngineId,
    KubernetesService? kubernetes,
  }) async {
    Future<Map<String, Object?>> observe() => observeRetainedCleanupRecord(
      record,
      includeProgress: true,
      readInventory: readInventory,
      kubernetes: kubernetes,
    );
    var observation = await observe();
    if (observation['observation'] != 'absent') return observation;
    final engineId = record.engineId;
    String? issue;
    if (!record.isKubernetes && (readEngineId != null || engineId != null)) {
      issue = dockerEngineIdentityIssue(
        engineId,
        await (readEngineId ?? _containers.readEngineId)(),
      );
      if (issue != null) {
        return {
          ...observation,
          'progress': 'unavailable',
          'reason': issue,
          'reconciliation': 'deferred',
        };
      }
    }
    final settled = await registry.confirmRetainedCleanupAbsent(
      record,
      () async {
        observation = await observe();
        if (observation['observation'] != 'absent') return false;
        if (!record.isKubernetes && engineId != null) {
          issue = dockerEngineIdentityIssue(
            engineId,
            await _containers.readEngineId(),
          );
        }
        return issue == null;
      },
    );
    if (settled) {
      observation['status'] = RetainedCleanupStatus.alreadyAbsent.name;
      observation['reason'] = 'absenceVerified';
    }
    if (observation['observation'] == 'absent') {
      if (issue != null) {
        observation['progress'] = 'unavailable';
        observation['reason'] = issue;
      }
      observation['reconciliation'] = settled ? 'settled' : 'deferred';
    }
    return observation;
  }

  Future<ContainerSnapshotInfo?> _inspectContainer(String ref) async {
    try {
      return await _containers.inspect(ref);
    } on GcmException catch (error) {
      if (error.code != GcmErrorCode.notFound) rethrow;
      return null;
    }
  }

  Future<String?> _directoryRetention(
    RetainedContainer row,
    Iterable<RetainedContainer> retained,
    List<_Resource> legacy,
  ) async {
    final live = await _containers.inspectForCleanup(row.id);
    if (live == null) {
      return await _containers.inspectForCleanup(row.name) == null
          ? 'missing'
          : 'identityChanged';
    }
    return _directoryProtection(live, row, retained, legacy).firstOrNull;
  }

  static List<String> _directoryProtection(
    ContainerSnapshotInfo live,
    RetainedContainer row,
    Iterable<RetainedContainer> retained,
    List<_Resource> legacy,
  ) {
    if (!_matchesRetained(live, row)) return ['identityChanged'];
    final exit = _stoppedExit(live);
    return [
      if (exit == null)
        live.state == ContainerState.stopped
            ? 'notExited'
            : live.state.wireName,
      if (row.keep) 'keep',
      if (exit != null && exit != row.collectedExit) 'resultsPending',
      if (retained.any((other) => other.dependsOn.contains(row.id)))
        'dependency',
      if (legacy.any(
        (record) =>
            record.kind == 'container' &&
            (record.reference == row.id ||
                (record.reference == row.name &&
                    record.identity ==
                        live.createdAt?.toUtc().toIso8601String())),
      ))
        'projectReference',
    ];
  }

  static bool _matchesRetained(
    ContainerSnapshotInfo live,
    RetainedContainer row,
  ) {
    final raw = live.rawConfiguration['docker'];
    return raw is Map &&
        raw['Id'] == row.id &&
        live.id == row.name &&
        live.labels[composeTaskLabel] == row.name;
  }

  static String? _stoppedExit(ContainerSnapshotInfo live) {
    final raw = live.rawConfiguration['docker'];
    final state = raw is Map ? raw['State'] : null;
    if (state
        case {
          'Status': 'exited',
          'Running': false,
          'FinishedAt': final String exit,
        }
        when DateTime.tryParse(exit) != null) {
      return exit;
    }
    return null;
  }

  Future<Map<String, Object?>?> recordRetainedContainer({
    required DirectoryRegistry registry,
    required String path,
    required String id,
    required String purpose,
    required List<String> dependsOn,
    required List<String> supersedes,
    required bool resultsCollected,
    required bool? keep,
  }) => _serial(() async {
    if (RegExp(r'^[0-9a-f]{64}$').hasMatch(id) &&
        (await registry.unclassifiedContainers(path)).contains(id)) {
      await _restoreRetainedRegistration(registry, path, id);
    }
    final updated = await registry.updateRetainedContainer(path, id, (
      row,
      owned,
    ) async {
      bool reaches(String later, Set<String> visited) {
        if (later == id) return true;
        if (!visited.add(later)) return false;
        return owned[later]?.dependsOn.any((next) => reaches(next, visited)) ??
            false;
      }

      if (purpose.trim().isEmpty ||
          supersedes.isNotEmpty ||
          dependsOn.any(
            (reference) =>
                !owned.containsKey(reference) || reaches(reference, {}),
          )) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          '留存容器需要非空用途和同目录无环依赖，依赖使用完整容器 ID，替代关系仅适用于项目资源。',
        );
      }
      String? exit;
      if (resultsCollected) {
        final live = await _inspectContainer(id);
        if (live != null && _matchesRetained(live, row)) {
          exit = _stoppedExit(live);
        }
        if (exit == null) {
          throw const GcmException(
            GcmErrorCode.conflict,
            '仅可确认实际身份匹配且已退出的留存容器产物。',
          );
        }
      }
      return RetainedContainer(
        id: row.id,
        name: row.name,
        purpose: purpose,
        collectedExit: exit,
        keep: keep ?? row.keep,
        dependsOn: dependsOn.toSet().toList(),
      );
    });
    return updated == null ? null : _directoryResource(path, updated).data;
  });

  Future<void> _restoreRetainedRegistration(
    DirectoryRegistry registry,
    String path,
    String id,
  ) async {
    final live = await _inspectContainer(id);
    final raw = live?.rawConfiguration['docker'];
    final name = live?.labels[composeTaskLabel];
    if (raw is Map &&
        raw['Id'] == id &&
        name != null &&
        name == live?.id &&
        RegExp(r'^gcm-task-[0-9a-f]{32}$').hasMatch(name) &&
        live?.labels['com.docker.compose.oneoff']?.toLowerCase() == 'true') {
      await registry.registerRetainedContainer(path, id, name);
    }
  }

  Future<List<RetainedContainer>> _retainedIn(
    DirectoryRegistry registry,
    String path,
  ) async {
    for (final id in await registry.unclassifiedContainers(path)) {
      await _restoreRetainedRegistration(registry, path, id);
    }
    return registry.retainedContainers(path);
  }

  Future<Map<String, Object?>> plan(
    String? project, {
    String? path,
    DirectoryRegistry? registry,
    bool registeredContainersOnly = false,
    DirectoryCleanupPolicy? batchPolicy,
  }) => _serial(() async {
    if (project != null) _project(project);
    final all = await _all();
    final directoryIdentity = path == null
        ? null
        : await registry!.directoryIdentity(path);
    final retainedOnly = registeredContainersOnly || batchPolicy != null;
    final directoryRows = path == null
        ? const <RetainedContainer>[]
        : retainedOnly
        ? await registry!.retainedContainers(path)
        : await _retainedIn(registry!, path);
    final pending = path == null
        ? const <String>{}
        : {
            for (final record in await registry!.retainedCleanupRecords(path))
              if (record.outcome.status.needsReadback) record.id,
          };
    final operationPending =
        path != null &&
        (await registry!.pendingIntents()).any(
          (intent) => intent.directory == path,
        );
    // Preserve the project selector contract when there are no directory records.
    final approvalPath =
        batchPolicy == null && project != null && directoryRows.isEmpty
        ? null
        : path;
    final rows = [
      if (project != null && !retainedOnly)
        ...all.where((row) => row.project == project),
      if (path != null)
        for (final row in directoryRows) _directoryResource(path, row),
    ];
    final candidates = <Map<String, Object?>>[];
    final retained = <Map<String, Object?>>[];
    for (final row in rows) {
      final reason = row.data.containsKey('path')
          ? pending.contains(row.id)
                ? 'deletePending'
                : operationPending
                ? 'operationPending'
                : await _directoryRetention(
                    directoryRows.firstWhere((item) => item.id == row.id),
                    directoryRows,
                    all,
                  )
          : await _retention(row, all);
      final item = <String, Object?>{
        ...row.data,
        if (row.data.containsKey('path') && reason == 'resultsPending')
          'resultsCollected': false,
        'reason': reason ?? 'eligible',
        'dataEffect': row.kind == 'container'
            ? row.data.containsKey('path')
                  ? '删除容器可写层；卷和宿主挂载数据保留'
                  : '删除容器可写层；宿主挂载数据保留'
            : '删除此镜像引用，共享层可能保留',
      };
      (reason == null ? candidates : retained).add(item);
    }
    _plans.removeWhere((_, p) => !_clock().isBefore(p.expiresAt));
    _plans.removeWhere(
      (_, p) =>
          batchPolicy == null &&
          p.batchPolicy == null &&
          !p.workspaceRelease &&
          p.originalPlanId == null &&
          (approvalPath == null
              ? p.project == project && p.path == null
              : p.path == approvalPath),
    );
    final planId = _token();
    final expires = _clock().add(const Duration(minutes: 30));
    _plans[planId] = _CleanupPlan(
      project,
      approvalPath,
      expires,
      {
        for (final row in candidates)
          row['id'] as String: rows.singleWhere((r) => r.id == row['id']),
      },
      requestedPath: path,
      directoryIdentity: directoryIdentity,
      batchPolicy: batchPolicy,
    );
    return {
      'project': ?project,
      'path': ?approvalPath,
      'planId': planId,
      'expiresAt': expires.toUtc().toIso8601String(),
      'requiresApproval': true,
      'candidates': candidates,
      'retained': retained,
    };
  });

  Future<Map<String, Object?>> recheckRetainedCleanup({
    required String? project,
    required String path,
    required DirectoryRegistry registry,
    required String originalPlanId,
    KubernetesService? kubernetes,
  }) => _serial(() async {
    final history = await registry.retainedCleanupRecords(path);
    final original = history.where((record) => record.planId == originalPlanId);
    if (original.isEmpty) {
      throw const GcmException(GcmErrorCode.notFound, '该管理目录没有此计划的回收记录。');
    }
    final latest = {for (final record in history) record.id: record};
    final identity = await registry.directoryIdentity(path);
    final retained = identity == null
        ? const <RetainedContainer>[]
        : await registry.retainedContainers(path);
    final owned = {for (final row in retained) row.id: row};
    final operationPending = (await registry.pendingIntents()).any(
      (intent) => intent.directory == path,
    );
    final candidates = <String, _Resource>{};
    final records = <Map<String, Object?>>[];
    for (final record in original) {
      if (record.outcome.status.needsReadback) {
        records.add(
          await reconcileRetainedCleanup(
            registry,
            record,
            kubernetes: kubernetes,
          ),
        );
        continue;
      }
      if (record.outcome.status != RetainedCleanupStatus.failed ||
          latest[record.id] != record) {
        continue;
      }
      if (record.workspaceKind != null) {
        records.add({
          ...record.toJson(),
          'progress': record.volumeTarget == null
              ? 'requiresWorkspacePreview'
              : 'requiresDeepPreview',
        });
        continue;
      }
      final row = owned[record.id];
      String? reason;
      if (record.directoryIdentity == null) {
        reason = 'directoryIdentityUnverified';
      } else if (identity != record.directoryIdentity) {
        reason = 'directoryIdentityChanged';
      } else if (row == null || row.name != record.reference) {
        reason = 'recordChanged';
      } else if (operationPending) {
        reason = 'operationPending';
      } else {
        try {
          reason = await _directoryRetention(row, retained, await _all());
        } on Object {
          reason = 'readbackUnavailable';
        }
      }
      if (reason == null) {
        candidates[record.id] = _directoryResource(path, row!);
      } else {
        records.add({
          ...record.toJson(),
          'reason': reason,
          'progress': switch (reason) {
            'missing' => 'alreadyAbsent',
            'readbackUnavailable' => 'unavailable',
            _ => 'drifted',
          },
        });
      }
    }
    final now = _clock();
    final expires = now.add(const Duration(minutes: 30));
    String? planId;
    if (candidates.isNotEmpty) {
      _plans.removeWhere((_, plan) => !now.isBefore(plan.expiresAt));
      planId = _token();
      _plans[planId] = _CleanupPlan(
        project,
        path,
        expires,
        candidates,
        requestedPath: path,
        directoryIdentity: identity,
        originalPlanId: originalPlanId,
      );
    }
    return {
      'path': path,
      'originalPlanId': originalPlanId,
      'planId': ?planId,
      if (planId != null) 'expiresAt': expires.toUtc().toIso8601String(),
      'requiresApproval': true,
      'candidates': [
        for (final row in candidates.values)
          {...row.data, 'reason': 'failed', 'dataEffect': '删除容器可写层；卷和宿主挂载数据保留'},
      ],
      'records': records,
    };
  });

  // Validate the whole selection before any directory can submit work.
  void validateHistoryBatch(List<CleanupHistoryApproval> approvals) {
    if (approvals.isEmpty ||
        approvals.map((item) => item.path).toSet().length != approvals.length ||
        approvals.map((item) => item.planId).toSet().length !=
            approvals.length) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '请选择非空且不重复的管理目录与计划。',
      );
    }
    for (final approval in approvals) {
      final plan = _plans[approval.planId];
      if (plan == null) {
        throw const GcmException(GcmErrorCode.conflict, '批量清理计划不存在，请重新预览。');
      }
      if (plan.batchPolicy == null || plan.requestedPath != approval.path) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          '仅可批准对应管理目录的历史批量计划。',
        );
      }
      _validateApproved(plan, approval.approved);
    }
  }

  static void _validateApproved(_CleanupPlan plan, List<String> approved) {
    if (approved.isEmpty ||
        approved.toSet().length != approved.length ||
        approved.any((id) => !plan.candidates.containsKey(id))) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '仅可批准计划中非空、不重复的候选 ID',
      );
    }
  }

  Future<Map<String, Object?>> execute({
    required String? project,
    String? path,
    DirectoryRegistry? registry,
    required String planId,
    required List<String> approved,
    String? confirmedVolume,
    RetainedCleanupSource source = RetainedCleanupSource.manual,
    bool historyBatch = false,
    bool preauthorized = false,
  }) => _serial(() async {
    if (project != null) _project(project);
    final plan = _plans[planId];
    if (plan == null ||
        (plan.batchPolicy != null) != historyBatch ||
        (plan.workspaceAuthorization != null) != preauthorized ||
        plan.project != project ||
        plan.requestedPath != path ||
        (path != null &&
            (plan.directoryIdentity == null ||
                plan.directoryIdentity !=
                    await registry!.directoryIdentity(path))) ||
        !_clock().isBefore(plan.expiresAt)) {
      throw const GcmException(
        GcmErrorCode.conflict,
        '清理计划不存在、已过期或不属于所选范围，请重新获取',
      );
    }
    _validateApproved(plan, approved);
    if (plan.deepCleanup
        ? approved.length != 1 || confirmedVolume != approved.single
        : confirmedVolume != null) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '深度清理须在逐卷二次确认后提交同一卷 ID。其他清理模式不接受卷确认。',
      );
    }
    // Consume before side effects: replay cannot broaden or repeat approval.
    _plans.remove(planId);
    if (plan.deepCleanup) {
      return _executeDeepCleanup(
        plan,
        planId,
        approved.single,
        registry!,
        source,
      );
    }
    if (plan.workspaceAction != null) {
      return _executeWorkspacePower(plan, planId, approved, registry!);
    }
    if (plan.workspaceRelease) {
      return _executeWorkspaceRelease(
        plan,
        planId,
        approved,
        registry!,
        source,
      );
    }
    final deleted = <String>[];
    final alreadyAbsent = <String>[];
    final pending = <String>[];
    final skipped = <Map<String, Object?>>[];
    final failed = <Map<String, Object?>>[];
    final audit = <Map<String, Object?>>[];
    // Containers first; images are evaluated against fresh runtime references.
    final candidates = [for (final id in approved) plan.candidates[id]!]
      ..sort((a, b) {
        final order = a.kind.compareTo(b.kind);
        return order == 0 ? a.id.compareTo(b.id) : order;
      });
    for (final candidate in candidates) {
      final id = candidate.id;
      final isImage = candidate.kind == 'image';
      var reachedDelete = false;
      void reportAudit(String? status) =>
          addImageDeletionAuditStatus(audit, candidate.reference, status);
      void auditDecision(ImageDeletionResult result, String reason) {
        if (!isImage) return;
        reportAudit(
          _images.deletionAudit
              ?.record(
                source: ImageDeletionSource.approvedCleanup,
                project: project,
                reference: candidate.reference,
                imageId: candidate.identity,
                result: result,
                reason: reason,
              )
              .name,
        );
      }

      try {
        if (path != null && candidate.data.containsKey('path')) {
          final outcome = await registry!.reclaimRetainedContainer(
            path,
            id,
            planId: planId,
            reference: candidate.reference,
            source: source,
            time: _clock(),
            expectedDirectoryIdentity: plan.directoryIdentity!,
            originalPlanId: plan.originalPlanId,
            batchPolicy: plan.batchPolicy,
            reclaim: (row, retained, beforeDelete) async {
              if (row == null ||
                  jsonEncode(_directoryResource(path, row).data) !=
                      jsonEncode(candidate.data)) {
                return (
                  status: RetainedCleanupStatus.skipped,
                  reason: 'recordChanged',
                );
              }
              final reason = await _containers.deleteStoppedDockerContainer(
                id,
                name: row.name,
                recheck: () async {
                  if (!_clock().isBefore(plan.expiresAt)) return 'planExpired';
                  if (await registry.directoryIdentity(path) !=
                      plan.directoryIdentity) {
                    return 'ownerChanged';
                  }
                  return _directoryRetention(row, retained, await _all());
                },
                beforeDelete: () async =>
                    beforeDelete(engineId: await _containers.readEngineId()),
              );
              return switch (reason) {
                null => (
                  status: RetainedCleanupStatus.deleted,
                  reason: 'absenceVerified',
                ),
                'missing' => (
                  status: RetainedCleanupStatus.alreadyAbsent,
                  reason: reason,
                ),
                'stillPresent' ||
                'submissionUnverified' ||
                'readbackUnavailable' => (
                  status: RetainedCleanupStatus.pending,
                  reason: reason,
                ),
                'permissionDenied' => (
                  status: RetainedCleanupStatus.failed,
                  reason: reason,
                ),
                _ => (status: RetainedCleanupStatus.skipped, reason: reason),
              };
            },
          );
          switch (outcome.status) {
            case RetainedCleanupStatus.deleted:
              deleted.add(id);
            case RetainedCleanupStatus.alreadyAbsent:
              alreadyAbsent.add(id);
            case RetainedCleanupStatus.submitted ||
                RetainedCleanupStatus.pending:
              pending.add(id);
            case RetainedCleanupStatus.skipped:
              skipped.add({'id': id, 'reason': outcome.reason});
            case RetainedCleanupStatus.failed:
              failed.add({'id': id, 'error': outcome.reason});
          }
          continue;
        }
        final all = await _all();
        final row = all
            .where((r) => r.id == id && r.project == project)
            .firstOrNull;
        String? reason;
        if (row == null || jsonEncode(row.data) != jsonEncode(candidate.data)) {
          reason = 'recordChanged';
        } else {
          reason = await _retention(row, all);
        }
        if (reason != null) {
          auditDecision(ImageDeletionResult.retained, reason);
          skipped.add({'id': id, 'reason': reason});
          continue;
        }
        if (row!.kind == 'container') {
          await _containers.delete(row.reference, force: false);
        } else {
          reachedDelete = true;
          final status = await _images.delete(
            row.reference,
            expectedImageId: row.identity,
            project: project,
            source: ImageDeletionSource.approvedCleanup,
          );
          reportAudit(status?.name);
        }
        // Persist before reporting success. Disk errors are returned explicitly.
        final remaining = await _read(row.project);
        remaining.removeWhere((r) => r.id == id);
        await _write(row.project, remaining);
        deleted.add(id);
      } on ImageDeletionBlocked catch (error) {
        if (reachedDelete) {
          reportAudit(error.auditStatus);
        } else {
          auditDecision(ImageDeletionResult.retained, error.reason);
        }
        skipped.add({'id': id, 'reason': error.reason});
      } on Object catch (error) {
        if (reachedDelete) {
          if (error is GcmException) reportAudit(error.auditStatus);
        } else {
          auditDecision(
            ImageDeletionResult.failed,
            error is GcmException
                ? error.code.wireName
                : GcmErrorCode.internal.wireName,
          );
        }
        failed.add({
          'id': id,
          'error': candidate.data.containsKey('path')
              ? error is GcmException
                    ? error.code.wireName
                    : GcmErrorCode.internal.wireName
              : error.toString(),
        });
      }
    }
    return {
      'project': ?project,
      'path': ?plan.path,
      'planId': planId,
      'deleted': deleted,
      if (alreadyAbsent.isNotEmpty) 'alreadyAbsent': alreadyAbsent,
      if (pending.isNotEmpty) 'pending': pending,
      'skipped': skipped,
      'failed': failed,
      if (audit.isNotEmpty) 'imageDeletionAudit': audit,
    };
  });
}

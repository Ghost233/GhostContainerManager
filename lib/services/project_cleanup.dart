/// Persistent project resource relationships and approval-bound cleanup.
library;

// Named public dependencies mirror the other service constructors.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'container_models.dart';
import 'container_service.dart';
import 'errors.dart';
import 'image_deletion_audit.dart';
import 'image_models.dart';
import 'image_service.dart';

const _projectLabel = 'com.ghost233.project';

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
  _CleanupPlan(this.project, this.expiresAt, this.candidates);
  final String project;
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
    DateTime Function()? clock,
  }) : _containers = containers,
       _images = images,
       _clock = clock ?? DateTime.now {
    _images.bindImageRetention(_imageRetention);
  }

  /// Null selects an isolated in-memory store for UI tests.
  final String? directory;
  final Map<String, List<_Resource>> _memory = {};
  final ContainerService _containers;
  final ImageService _images;
  final DateTime Function() _clock;
  final Map<String, _CleanupPlan> _plans = {};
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
    final containers = await _containers.listContainers(const ContainerQuery());
    if (row.kind == 'container') {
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
      // A container's old tag may now resolve to different content. Its stored
      // descriptor, when present, remains authoritative. Unknown digests retain.
      for (final c in containers) {
        final image = c.rawConfiguration['image'];
        final descriptor = image is Map ? image['descriptor'] : null;
        final digest = descriptor is Map ? descriptor['digest'] : null;
        if (digest == row.identity) return 'containerReference';
        if (digest == null) {
          final aliases = {
            row.reference,
            for (final image in await _images.listImages())
              if (image.digest == row.identity) image.reference,
          };
          return aliases.contains(c.image)
              ? 'containerReference'
              : 'unknownContainerReference';
        }
      }
    }
    if (all.any(
      (r) => r.id != row.id && r.links('dependsOn').contains(row.id),
    )) {
      return 'dependency';
    }
    return null;
  }

  Future<Map<String, Object?>> plan(String project) => _serial(() async {
    _project(project);
    final all = await _all();
    final candidates = <Map<String, Object?>>[];
    final retained = <Map<String, Object?>>[];
    for (final row in all.where((r) => r.project == project)) {
      final reason = await _retention(row, all);
      final item = <String, Object?>{
        ...row.data,
        'reason': reason ?? 'eligible',
        'dataEffect': row.kind == 'container'
            ? '删除容器可写层；宿主挂载数据保留'
            : '删除此镜像引用，共享层可能保留',
      };
      (reason == null ? candidates : retained).add(item);
    }
    _plans.removeWhere((_, p) => !_clock().isBefore(p.expiresAt));
    // At most one outstanding plan per project; a fresh plan replaces old intent.
    _plans.removeWhere((_, p) => p.project == project);
    final planId = _token();
    final expires = _clock().add(const Duration(minutes: 30));
    _plans[planId] = _CleanupPlan(project, expires, {
      for (final row in candidates)
        row['id'] as String: all.singleWhere((r) => r.id == row['id']),
    });
    return {
      'project': project,
      'planId': planId,
      'expiresAt': expires.toUtc().toIso8601String(),
      'requiresApproval': true,
      'candidates': candidates,
      'retained': retained,
    };
  });

  Future<Map<String, Object?>> execute({
    required String project,
    required String planId,
    required List<String> approved,
  }) => _serial(() async {
    _project(project);
    final plan = _plans[planId];
    if (plan == null ||
        plan.project != project ||
        !_clock().isBefore(plan.expiresAt)) {
      throw const GcmException(
        GcmErrorCode.conflict,
        '清理计划不存在、已过期或不属于本项目，请重新获取',
      );
    }
    if (approved.isEmpty ||
        approved.toSet().length != approved.length ||
        approved.any((id) => !plan.candidates.containsKey(id))) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '仅可批准计划中非空、不重复的候选 ID',
      );
    }
    // Consume before side effects: replay cannot broaden or repeat approval.
    _plans.remove(planId);
    final deleted = <String>[];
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
        final remaining = await _read(project);
        remaining.removeWhere((r) => r.id == id);
        await _write(project, remaining);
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
        failed.add({'id': id, 'error': error.toString()});
      }
    }
    return {
      'project': project,
      'planId': planId,
      'deleted': deleted,
      'skipped': skipped,
      'failed': failed,
      if (audit.isNotEmpty) 'imageDeletionAudit': audit,
    };
  });
}

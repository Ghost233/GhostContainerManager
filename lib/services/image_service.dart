/// Image domain service (T5, issue #20): list/inspect/delete/pull built on
/// the image-domain bridge seam.
///
/// Every entry point validates the reference before it crosses the bridge.
/// Docker checks runtime references when it removes the requested reference.
library;

// 公共命名参数 bridge 保持可见名。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';

import '../bridge/container_bridge.dart';
import 'container_models.dart';
import 'directory_registry.dart'
    show RetainedCleanupOutcome, RetainedCleanupStatus;
import 'errors.dart';
import 'image_archive.dart';
import 'image_deletion_audit.dart';
import 'image_models.dart';
import 'resource_protection.dart';
import 'system_parser.dart';

/// A verified reason that GCM retained a local image reference.
class ImageDeletionBlocked extends GcmException {
  const ImageDeletionBlocked(
    this.reason,
    String message, {
    super.hint,
    super.auditStatus,
  }) : super(GcmErrorCode.conflict, message);

  final String reason;

  @override
  ImageDeletionBlocked withAuditStatus(String status) =>
      ImageDeletionBlocked(reason, message, hint: hint, auditStatus: status);
}

class ImageService {
  ImageService({
    required ContainerBridge bridge,
    this.deletionAudit,
    void Function()? onChanged,
    ReadResourceProtection? readProtection,
  }) : _bridge = bridge,
       _onChanged = onChanged,
       _readProtection = readProtection,
       archives = ImageArchiveService(bridge, onChanged: onChanged);

  final ContainerBridge _bridge;
  final ImageArchiveService archives;
  final ImageDeletionAudit? deletionAudit;
  final void Function()? _onChanged;
  final ReadResourceProtection? _readProtection;

  Future<({bool keep, String? project})> Function(
    String reference,
    String imageId,
  )?
  _retention;
  Future<void> _retentionTail = Future<void>.value();

  /// ProjectCleanup supplies the shared, persisted project relationship store.
  void bindImageRetention(
    Future<({bool keep, String? project})> Function(
      String reference,
      String imageId,
    )
    retention,
  ) {
    if (_retention != null) {
      throw StateError('Image retention is already bound');
    }
    _retention = retention;
  }

  /// Serialize GCM keep writes with the final check and the delete command.
  Future<T> serializeImageRetention<T>(Future<T> Function() action) {
    final result = _retentionTail.then((_) => action());
    _retentionTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  String requireImageId(ImageInspection image) {
    final imageId = image.digest;
    if (imageId == null || !isFullImageId(imageId)) {
      throw ImageDeletionBlocked(
        'identityUnknown',
        '无法核实镜像 ${image.reference} 的完整 ID。',
      );
    }
    return imageId;
  }

  int _pullCounter = 0;

  /// Fresh unfiltered image list, parsed and typed.
  Future<List<ImageInfo>> listImages() async {
    try {
      final raw = await _bridge.imageList();
      return raw.map(ImageInfo.fromMap).toList(growable: false);
    } on BridgeCallException catch (e) {
      throw mapImageFailure(e, operation: 'list');
    }
  }

  /// Config summary of one image (index + manifest + config rebuild).
  Future<ImageInspection> inspect(String reference) async {
    final parsed = validateImageReference(reference);
    try {
      return ImageInspection.fromMap(
        await _bridge.imageInspect(parsed.reference),
      );
    } on BridgeCallException catch (e) {
      throw mapImageFailure(
        e,
        operation: 'inspect',
        reference: parsed.reference,
      );
    }
  }

  /// Raw JSON object returned by `docker image inspect <reference>`.
  Future<Map<String, Object?>> inspectImage(String reference) async {
    final parsed = validateImageReference(reference);
    final BridgeCommandResult result;
    try {
      result = await _bridge.imageInspectRaw(parsed.reference);
    } on BridgeCallException catch (e) {
      throw mapImageFailure(
        e,
        operation: 'inspect',
        reference: parsed.reference,
      );
    }
    _ensureImageCommandOk(
      result,
      operation: 'inspect',
      reference: parsed.reference,
    );
    try {
      final decoded = jsonDecode(result.stdout);
      if (decoded is List && decoded.length == 1 && decoded.single is Map) {
        return Map<String, Object?>.from(decoded.single as Map);
      }
      if (decoded is Map) {
        return Map<String, Object?>.from(decoded);
      }
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        '无法解析镜像 ${parsed.reference} 的 inspect JSON。',
        source: 'cli',
        cause: error,
      );
    }
    throw GcmException(
      GcmErrorCode.internal,
      '镜像 ${parsed.reference} 的 inspect 输出格式异常。',
      source: 'cli',
    );
  }

  /// Layer history returned by `docker image history`.
  Future<List<ImageHistoryLayer>> historyImage(String reference) async {
    final parsed = validateImageReference(reference);
    final BridgeCommandResult result;
    try {
      result = await _bridge.imageHistory(parsed.reference);
    } on BridgeCallException catch (e) {
      throw mapImageFailure(
        e,
        operation: 'history',
        reference: parsed.reference,
      );
    }
    _ensureImageCommandOk(
      result,
      operation: 'history',
      reference: parsed.reference,
    );
    final List<Map<String, Object?>> rows;
    try {
      rows = decodeJsonLinesOrArray(result.stdout, command: 'image history');
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        '无法解析镜像 ${parsed.reference} 的 history JSON。',
        source: 'cli',
        cause: error,
      );
    }
    return rows
        .map((row) {
          final sizeRaw = row['Size'];
          final createdAt = row['CreatedAt'] as String?;
          final createdSince = row['CreatedSince'] as String?;
          final rawTags = row['Tags'];
          return ImageHistoryLayer(
            id: row['ID'] as String? ?? row['Id'] as String? ?? '<missing>',
            createdAt: createdAt == null || createdAt.isEmpty
                ? null
                : createdAt,
            createdSince: createdSince == null || createdSince.isEmpty
                ? null
                : createdSince,
            createdBy: row['CreatedBy'] as String? ?? '',
            sizeBytes: parseDockerByteSize(sizeRaw),
            sizeLabel: sizeRaw == null ? '0B' : '$sizeRaw',
            comment: row['Comment'] as String? ?? '',
            tags: rawTags is List
                ? rawTags.map((t) => '$t').toList(growable: false)
                : const <String>[],
          );
        })
        .toList(growable: false);
  }

  /// Standalone image build (`docker build`) independent of `ghostcontainer.toml`.
  Future<ImageBuildResult> buildImage({
    required String contextDir,
    String? dockerfile,
    String? tag,
    Map<String, String> buildArgs = const <String, String>{},
    String? target,
    bool noCache = false,
    String? platform,
    Duration? timeout,
  }) async {
    final context = contextDir.trim();
    if (context.isEmpty ||
        !context.startsWith('/') ||
        context.contains('\u0000') ||
        context.contains('\r') ||
        context.contains('\n')) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'contextDir 必须为绝对本地路径。',
      );
    }
    String? resolvedDockerfile;
    if (dockerfile != null) {
      final normalizedDockerfile = dockerfile.trim();
      if (dockerfile.contains('\u0000') ||
          normalizedDockerfile.isEmpty ||
          normalizedDockerfile.startsWith('-') ||
          normalizedDockerfile.contains('\u0000') ||
          normalizedDockerfile.contains('\r') ||
          normalizedDockerfile.contains('\n')) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          '非法的 dockerfile 路径。',
        );
      }
      if (normalizedDockerfile.startsWith('/')) {
        resolvedDockerfile = normalizedDockerfile;
      } else {
        final normalizedContext = _normalizeAbsolutePosixPath(context);
        final resolved = normalizedContext == null
            ? null
            : _resolveWithinDirectory(normalizedContext, normalizedDockerfile);
        if (resolved == null) {
          throw const GcmException(
            GcmErrorCode.invalidArgument,
            '非法的 dockerfile 路径：相对路径不能越出 contextDir。',
          );
        }
        resolvedDockerfile = resolved;
      }
    }
    String? normalizedTag;
    if (tag != null) {
      normalizedTag = _validateMutableTag(tag);
    }
    final normalizedArgs = validateDockerKeyValueMap(
      buildArgs,
      kind: 'buildArg',
    );
    final normalizedTarget = _validateOptionalFlagValue(target, 'target');
    final normalizedPlatform = _validatePlatform(platform);
    final BridgeCommandResult result;
    try {
      result = await _bridge.imageBuild(
        contextDir: context,
        dockerfile: resolvedDockerfile,
        tag: normalizedTag,
        buildArgs: normalizedArgs,
        target: normalizedTarget,
        noCache: noCache,
        platform: normalizedPlatform,
        timeout: timeout,
      );
    } on BridgeCallException catch (e) {
      throw mapImageFailure(e, operation: 'build', reference: normalizedTag);
    }
    _ensureImageCommandOk(result, operation: 'build', reference: normalizedTag);
    _onChanged?.call();
    final tailed = _tailOutput(_combineOutput(result));
    return ImageBuildResult(
      tag: normalizedTag,
      exitCode: result.exitCode,
      output: tailed.value,
      truncated: result.outputMayBeIncomplete || tailed.truncated,
    );
  }

  /// Creates tag [target] referring to [source] (`docker image tag`).
  Future<void> tagImage(String source, String target) async {
    final src = validateImageReference(source).reference;
    final dst = _validateMutableTag(target);
    try {
      await _bridge.imageTag(source: src, target: dst);
    } on BridgeCallException catch (e) {
      throw mapImageFailure(e, operation: 'tag', reference: src);
    }
    _onChanged?.call();
  }

  /// Pushes [reference] to a registry (`docker image push`).
  Future<ImagePushResult> pushImage(
    String reference, {
    Duration? timeout,
  }) async {
    final normalized = validateImageReference(reference).reference;
    final BridgeCommandResult result;
    try {
      result = await _bridge.imagePush(normalized, timeout: timeout);
    } on BridgeCallException catch (e) {
      throw mapImageFailure(e, operation: 'push', reference: normalized);
    }
    _ensureImageCommandOk(result, operation: 'push', reference: normalized);
    final tailed = _tailOutput(_combineOutput(result));
    return ImagePushResult(
      reference: normalized,
      exitCode: result.exitCode,
      output: tailed.value,
      truncated: result.outputMayBeIncomplete || tailed.truncated,
    );
  }

  static const Set<String> _pruneBlockingProtectionReasons = <String>{
    'keep',
    'kubernetesPodImageId',
    'composeImageReference',
    'longTermRetention',
    'deletePending',
    'projectReference',
    'pausedThisRun',
    'operationPending',
  };

  static String? _blockingProtectionReason(ResourceProtection protection) {
    if (protection.builtin) return 'builtin';
    for (final reason in protection.reasons) {
      if (_pruneBlockingProtectionReasons.contains(reason)) return reason;
      if (reason.startsWith('kubernetes') &&
          !reason.endsWith('Incomplete') &&
          !reason.endsWith('Unverified')) {
        return reason;
      }
    }
    if (protection.retained && protection.reasons.isEmpty) return 'retained';
    return null;
  }

  static final RegExp _fullContainerId = RegExp(r'^[0-9a-f]{64}$');

  Future<Set<String>> _readRunningDockerImageIds() async {
    final List<Map<String, Object?>> rows;
    try {
      rows = await _bridge.containerList();
    } on Object {
      // Fail closed when Docker containers cannot be inspected: skip nothing.
      return const <String>{};
    }
    final seenIds = <String>{};
    final imageIds = <String>{};
    for (final row in rows) {
      final ContainerSnapshotInfo container;
      try {
        container = ContainerSnapshotInfo.fromMap(row);
      } on Object {
        return const <String>{};
      }
      final docker = container.rawConfiguration['docker'];
      final dockerId = container.dockerId;
      final state = container.dockerState;
      final imageId = docker is Map ? docker['Image'] : null;
      final hostConfig = docker is Map ? docker['HostConfig'] : null;
      if (docker is! Map ||
          state == null ||
          dockerId == null ||
          !_fullContainerId.hasMatch(dockerId) ||
          !seenIds.add(dockerId) ||
          imageId is! String ||
          !isFullImageId(imageId)) {
        // Incomplete or unverified container inventory: fail closed.
        return const <String>{};
      }
      if (container.state == ContainerState.running &&
          state['Running'] == true &&
          state['Status'] == 'running' &&
          state['Paused'] != true &&
          state['Restarting'] != true &&
          hostConfig is Map &&
          hostConfig['AutoRemove'] == false) {
        imageIds.add(imageId);
      }
    }
    return imageIds;
  }

  Future<void> _checkPruneImagesLocked({
    required bool all,
    required Map<ResourceKey, ResourceProtection>? protections,
    bool skipRunning = true,
  }) async {
    final retention = _retention;
    if (retention == null && protections == null) return;
    final images = await listImages();
    final candidates = all ? images : images.where((image) => image.isDangling);
    final kept = <String>{};
    final protectedRefs = <String>{};
    String? protectedReason;
    Set<String>? runningImageIds;
    for (final image in candidates) {
      final imageId = image.digest;
      if (imageId == null || !isFullImageId(imageId)) {
        throw ImageDeletionBlocked(
          'identityUnknown',
          '无法核实镜像 ${image.displayReference} 的完整 ID，已阻止批量清理。',
        );
      }
      final isKept = retention != null
          ? (await retention(image.reference, imageId)).keep
          : false;
      final protection = protections?[(kind: 'image', identity: imageId)];
      final reason = protection == null
          ? null
          : _blockingProtectionReason(protection);
      if (!isKept && reason == null) continue;
      if (all && skipRunning) {
        runningImageIds ??= await _readRunningDockerImageIds();
        if (runningImageIds.contains(imageId)) continue;
      }
      if (isKept) {
        kept.add(image.displayReference);
      }
      if (reason != null) {
        protectedRefs.add(image.displayReference);
        protectedReason ??= reason;
      }
    }
    if (kept.isNotEmpty) {
      throw ImageDeletionBlocked(
        'keep',
        '镜像 ${kept.join('、')} 受项目保留记录保护，已阻止批量清理。',
        hint: '请先解除保留，或逐个删除未受保护的镜像。',
      );
    }
    if (protectedRefs.isNotEmpty) {
      throw ImageDeletionBlocked(
        protectedReason!,
        '镜像 ${protectedRefs.join('、')} 受保护（$protectedReason），已阻止批量清理。',
        hint: '请先解除引用或保护，或逐个删除未受保护的镜像。',
      );
    }
  }

  /// Validates that pruning unused images is allowed without holding
  /// [serializeImageRetention] while calling [readProtection], avoiding AB-BA
  /// lock inversion with `ProjectCleanup` (`_serial` -> `serializeImageRetention`).
  Future<void> ensurePruneImagesAllowed({
    bool all = false,
    ReadResourceProtection? readProtection,
    bool skipRunning = true,
  }) async {
    final reader = readProtection ?? _readProtection;
    final protections = reader == null ? null : await reader('image');
    if (_retention == null && protections == null) return;
    await serializeImageRetention(
      () => _checkPruneImagesLocked(
        all: all,
        protections: protections,
        skipRunning: skipRunning,
      ),
    );
  }

  /// Prunes unused images (`all: false` removes dangling images only).
  ///
  /// When project retention or [readProtection] is bound, refuses to run if
  /// any candidate image is protected or lacks a verified full 64-hex digest.
  /// When [all] is `true`, images verified to be referenced by a running
  /// Docker container are skipped because Docker will not prune them (failing
  /// closed if container inspection fails or is incomplete).
  Future<ImagePruneResult> pruneImages({
    bool all = false,
    List<String> filters = const <String>[],
    ReadResourceProtection? readProtection,
  }) async {
    final normalizedFilters = validateDockerFilters(filters);
    final reader = readProtection ?? _readProtection;
    // Read protection inventory before entering serializeImageRetention so
    // ProjectCleanup._serial is never acquired inside serializeImageRetention.
    final protections = reader == null ? null : await reader('image');
    return serializeImageRetention(() async {
      await _checkPruneImagesLocked(all: all, protections: protections);
      final BridgeCommandResult result;
      try {
        result = await _bridge.imagePrune(all: all, filters: normalizedFilters);
      } on BridgeCallException catch (e) {
        throw mapImageFailure(e, operation: 'prune');
      }
      _ensureImageCommandOk(result, operation: 'prune');
      _onChanged?.call();
      final summary = parseDockerPruneOutput(result.stdout);
      final untagged = <String>[];
      final deleted = <String>[];
      for (final item in summary.deletedItems) {
        if (item.startsWith('untagged:')) {
          untagged.add(item.substring(9).trim());
        } else if (item.startsWith('deleted:')) {
          deleted.add(item.substring(8).trim());
        } else {
          deleted.add(item);
        }
      }
      final audit = deletionAudit;
      if (audit != null && (untagged.isNotEmpty || deleted.isNotEmpty)) {
        final engineId = await readDockerEngineId(_bridge);
        for (final reference in untagged) {
          audit.record(
            source: ImageDeletionSource.service,
            project: null,
            reference: reference,
            imageId: isFullImageId(reference) ? reference : null,
            reason: 'prune',
            result: ImageDeletionResult.tagRemoved,
            engineId: engineId,
          );
        }
        for (final reference in deleted) {
          audit.record(
            source: ImageDeletionSource.service,
            project: null,
            reference: reference,
            imageId: isFullImageId(reference) ? reference : null,
            reason: 'prune',
            result: ImageDeletionResult.deleted,
            engineId: engineId,
          );
        }
      }
      return ImagePruneResult(
        untagged: List<String>.unmodifiable(untagged),
        deleted: List<String>.unmodifiable(deleted),
        reclaimedBytes: summary.reclaimedBytes,
        rawOutput: summary.rawOutput,
      );
    });
  }

  /// Queries persisted image deletion audit records when [deletionAudit] is set.
  ({List<Map<String, Object?>> entries, int total}) queryDeletionAudit({
    DateTime? since,
    DateTime? until,
    String? project,
    String? reference,
    String? imageId,
    String? result,
    ImageDeletionSource? source,
    bool includeEngineId = false,
    int limit = 50,
    int offset = 0,
  }) {
    if (since != null && until != null && since.isAfter(until)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'since 必须早于或等于 until。',
      );
    }
    if (limit < 0 || offset < 0) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'limit 和 offset 不能为负数。',
      );
    }
    final audit = deletionAudit;
    if (audit == null) {
      return (entries: const <Map<String, Object?>>[], total: 0);
    }
    return audit.query(
      since: since,
      until: until,
      project: project,
      reference: reference,
      imageId: imageId,
      result: result,
      source: source,
      includeEngineId: includeEngineId,
      limit: limit,
      offset: offset,
    );
  }

  static String _validateMutableTag(String raw) {
    final trimmed = raw.trim();
    if (trimmed.contains('@') ||
        RegExp(r'^(sha256:)?[0-9a-f]{12,64}$').hasMatch(trimmed)) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        '目标镜像标签不能是摘要或原始镜像 ID：$raw',
      );
    }
    return validateImageReference(trimmed).reference;
  }

  static String? _validateOptionalFlagValue(String? raw, String field) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('-') ||
        raw.contains('\u0000') ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(raw)) {
      throw GcmException(GcmErrorCode.invalidArgument, '非法的 $field 参数：$raw');
    }
    return trimmed;
  }

  static String? _validatePlatform(String? raw) {
    final trimmed = _validateOptionalFlagValue(raw, 'platform');
    if (trimmed == null) return null;
    if (RegExp(r'\s').hasMatch(trimmed)) {
      throw GcmException(GcmErrorCode.invalidArgument, '非法的 platform 参数：$raw');
    }
    return trimmed;
  }

  static String? _normalizeAbsolutePosixPath(String path) {
    if (!path.startsWith('/')) return null;
    final parts = <String>[];
    for (final segment in path.split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (parts.isEmpty) return null;
        parts.removeLast();
        continue;
      }
      parts.add(segment);
    }
    return parts.isEmpty ? '/' : '/${parts.join('/')}';
  }

  static String? _resolveWithinDirectory(String baseDir, String relativePath) {
    final baseParts = baseDir == '/'
        ? <String>[]
        : baseDir.substring(1).split('/');
    final parts = List<String>.of(baseParts);
    for (final segment in relativePath.split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (parts.length <= baseParts.length) return null;
        parts.removeLast();
        continue;
      }
      parts.add(segment);
    }
    if (parts.length <= baseParts.length) return null;
    return '/${parts.join('/')}';
  }

  static void _ensureImageCommandOk(
    BridgeCommandResult result, {
    required String operation,
    String? reference,
  }) {
    if (result.ok) return;
    if (result.timedOut) {
      throw GcmException(
        GcmErrorCode.timeout,
        '镜像 $operation 超时。',
        source: 'cli',
      );
    }
    final message = _combineOutput(result);
    throw mapImageFailure(
      BridgeCallException(
        message.isEmpty ? 'exit ${result.exitCode}' : message,
      ),
      operation: operation,
      reference: reference,
    );
  }

  static String _combineOutput(BridgeCommandResult result) {
    final stdout = result.stdout.trimRight();
    final stderr = result.stderr.trimRight();
    if (stderr.isEmpty) return stdout;
    if (stdout.isEmpty) return stderr;
    return '$stdout\n$stderr';
  }

  static ({String value, bool truncated}) _tailOutput(
    String output, {
    int maxChars = 64 * 1024,
  }) {
    if (output.length <= maxChars) return (value: output, truncated: false);
    return (
      value: '…（前段输出已截断）\n${output.substring(output.length - maxChars)}',
      truncated: true,
    );
  }

  /// Deletes [reference] (tag removal; blob GC is upstream's business).
  ///
  /// Docker enforces its native image and tag deletion rules.
  Future<ImageDeletionAuditStatus?> delete(
    String reference, {
    String? expectedImageId,
    String? expectedProject,
    String? project,
    ImageDeletionSource source = ImageDeletionSource.service,
  }) => serializeImageRetention(() async {
    final auditedReference = validateImageReference(reference).reference;
    var auditedId = expectedImageId;
    var auditedProject = project ?? expectedProject;
    ImageDeletionAuditStatus? record(
      ImageDeletionResult result,
      String reason,
    ) => deletionAudit?.record(
      source: source,
      project: auditedProject,
      reference: auditedReference,
      imageId: auditedId,
      reason: reason,
      result: result,
    );
    try {
      final imageId = await _checkDeletion(
        auditedReference,
        expectedImageId: expectedImageId,
        expectedProject: expectedProject,
        onIdentity: (image, imageId) {
          auditedId ??= imageId;
          auditedProject ??= image.labels['com.ghost233.project'];
        },
        onProject: (project) => auditedProject ??= project,
      );
      // Recheck the mutable reference after reading project policy. Docker
      // has no atomic compare-and-remove for tags.
      await _checkIdentity(auditedReference, imageId, expectedProject);
      await _deleteReference(auditedReference);
      _onChanged?.call();
    } catch (error, stack) {
      final status = switch (error) {
        ImageDeletionBlocked(:final reason) => record(
          ImageDeletionResult.retained,
          reason,
        ),
        GcmException(:final code) => record(
          ImageDeletionResult.failed,
          code.wireName,
        ),
        _ => record(ImageDeletionResult.failed, GcmErrorCode.internal.wireName),
      };
      if (status == null) rethrow;
      final failure = error is GcmException
          ? error
          : GcmException(GcmErrorCode.internal, '删除镜像失败。', cause: error);
      Error.throwWithStackTrace(failure.withAuditStatus(status.name), stack);
    }
    return record(ImageDeletionResult.deleted, 'eligible');
  });

  Future<void> _deleteReference(String reference) async {
    try {
      await _bridge.imageDelete(reference);
    } on BridgeCallException catch (error) {
      throw mapImageFailure(error, operation: 'delete', reference: reference);
    }
  }

  Future<bool> workspaceImagePresent(String id) async =>
      (await _observeHistoryDeletion(id, id, null)).result !=
      ImageDeletionResult.deleted;

  /// Caller holds the image retention gate and journals before submitting.
  Future<RetainedCleanupOutcome> deleteWorkspaceImage(
    String id, {
    required String project,
    required Future<void> Function() beforeDelete,
  }) async {
    await _checkDeletion(id, expectedImageId: id, expectedProject: project);
    await beforeDelete();
    try {
      await _deleteReference(id);
    } on GcmException {
      return (
        status: RetainedCleanupStatus.pending,
        reason: 'submissionUnverified',
      );
    }
    try {
      final absent = !await workspaceImagePresent(id);
      if (absent) _onChanged?.call();
      return absent
          ? (status: RetainedCleanupStatus.deleted, reason: 'absenceVerified')
          : (status: RetainedCleanupStatus.pending, reason: 'stillPresent');
    } on Object {
      return (
        status: RetainedCleanupStatus.pending,
        reason: 'readbackUnavailable',
      );
    }
  }

  /// The caller holds the image retention gate while reading all protections.
  Future<({ImageDeletionResult result, String reason})> deleteVerifiedHistory({
    required String path,
    required String project,
    required String reference,
    required String imageId,
    required Future<void> Function() verifyBeforeSubmit,
    required Future<void> Function(Future<void> Function()) authorizeSubmission,
  }) async {
    final audit = deletionAudit;
    if (audit == null) {
      return (result: ImageDeletionResult.retained, reason: 'auditUnavailable');
    }
    var submitted = false;
    String? failure;
    String? engineId;
    try {
      await _checkDeletion(
        reference,
        expectedImageId: imageId,
        expectedProject: project,
      );
      await verifyBeforeSubmit();
      engineId = await readDockerEngineId(_bridge);
      await _checkIdentity(reference, imageId, project);
      await authorizeSubmission(() {
        final auditStatus = _recordHistory(
          path,
          reference,
          imageId,
          ImageDeletionResult.pending,
          'verifiedReplacement',
          engineId: engineId,
        );
        if (auditStatus != ImageDeletionAuditStatus.recorded) {
          throw const ImageDeletionBlocked('auditUnavailable', '无法登记待核对的镜像删除。');
        }
        submitted = true;
        return _deleteReference(reference);
      });
    } on GcmException catch (error) {
      failure = error is ImageDeletionBlocked
          ? error.reason
          : error.code.wireName;
      if (!submitted) {
        final result = ImageDeletionResult.retained;
        _recordHistory(path, reference, imageId, result, failure);
        return (result: result, reason: failure);
      }
    }
    final outcome = await _finishHistorySubmission(
      path,
      reference,
      imageId,
      failure,
      engineId: engineId,
    );
    if (outcome.result == ImageDeletionResult.deleted) _onChanged?.call();
    return outcome;
  }

  Future<({ImageDeletionResult result, String reason})?>
  readPendingHistoryDeletion({
    required String path,
    required String tag,
    required String imageId,
  }) async {
    final audit = deletionAudit;
    if (audit == null) return null;
    for (final reference in [tag, imageId]) {
      final last = audit
          .query(
            project: path,
            reference: reference,
            imageId: imageId,
            source: ImageDeletionSource.automaticHistory,
            includeEngineId: true,
            limit: 1,
            offset: 0,
          )
          .entries
          .firstOrNull;
      if (last?['result'] == ImageDeletionResult.pending.name) {
        return _finishHistorySubmission(
          path,
          reference,
          imageId,
          null,
          engineId: last?['engineId'] as String?,
        );
      }
    }
    return null;
  }

  Future<List<Map<String, Object?>>> reconcilePendingHistoryDeletions() =>
      serializeImageRetention(() async {
        final audit = deletionAudit;
        if (audit == null) return const [];
        // Capture the work list before settlement changes the pending set.
        final pending = audit
            .query(
              source: ImageDeletionSource.automaticHistory,
              result: ImageDeletionResult.pending.name,
              includeEngineId: true,
              limit: -1,
              offset: 0,
            )
            .entries;
        Future<String?>? engine;
        Future<String?> readEngine() => engine ??= readDockerEngineId(_bridge);
        return [
          for (final row in pending)
            await _reconcilePendingHistoryDeletion(row, readEngine),
        ];
      });

  Future<Map<String, Object?>> _reconcilePendingHistoryDeletion(
    Map<String, Object?> row,
    Future<String?> Function() readEngine,
  ) async {
    final path = row['project'];
    final reference = row['reference'];
    final imageId = row['imageId'];
    final engineId = row['engineId'] as String?;
    final observed =
        path is String &&
            path.startsWith('/') &&
            reference is String &&
            imageId is String &&
            isFullImageId(imageId)
        ? await _finishHistorySubmission(
            path,
            reference,
            imageId,
            null,
            engineId: engineId,
            readEngine: readEngine,
          )
        : (result: ImageDeletionResult.pending, reason: 'identityUnverified');
    return {
      ...(Map.of(row)..remove('engineId')),
      'path': path,
      'result': observed.result.name,
      'reason': observed.reason,
    };
  }

  ImageDeletionAuditStatus? _recordHistory(
    String path,
    String reference,
    String imageId,
    ImageDeletionResult result,
    String reason, {
    String? engineId,
  }) => deletionAudit?.record(
    source: ImageDeletionSource.automaticHistory,
    project: path,
    reference: reference,
    imageId: imageId,
    result: result,
    reason: reason,
    engineId: engineId,
  );

  Future<({ImageDeletionResult result, String reason})>
  _finishHistorySubmission(
    String path,
    String reference,
    String imageId,
    String? failure, {
    String? engineId,
    Future<String?> Function()? readEngine,
  }) async {
    Future<String?> readCurrentEngine() => readDockerEngineId(_bridge);
    if (readEngine != null || engineId != null) {
      final current = engineId == null
          ? null
          : await (readEngine ?? readCurrentEngine)();
      final reason = dockerEngineIdentityIssue(engineId, current);
      if (reason != null) {
        return (result: ImageDeletionResult.pending, reason: reason);
      }
    }
    final ({ImageDeletionResult result, String reason}) observed;
    try {
      observed = await _observeHistoryDeletion(reference, imageId, failure);
    } on Object {
      return (
        result: ImageDeletionResult.pending,
        reason: 'readbackUnavailable',
      );
    }
    if (observed.result != ImageDeletionResult.pending) {
      if (engineId != null) {
        final reason = dockerEngineIdentityIssue(
          engineId,
          await readCurrentEngine(),
        );
        if (reason != null) {
          return (result: ImageDeletionResult.pending, reason: reason);
        }
      }
      final receipt = deletionAudit?.settleHistorySubmission(
        path: path,
        reference: reference,
        imageId: imageId,
        result: observed.result,
        reason: observed.reason,
        engineId: engineId,
      );
      if (receipt != ImageDeletionAuditStatus.recorded) {
        return (
          result: ImageDeletionResult.pending,
          reason: 'auditUnavailable',
        );
      }
    }
    return observed;
  }

  Future<({ImageDeletionResult result, String reason})> _observeHistoryDeletion(
    String reference,
    String imageId,
    String? failure,
  ) async {
    Future<String?> resolve(String name) async {
      try {
        return requireImageId(await inspect(name));
      } on GcmException catch (error) {
        final cause = error.cause;
        if (error.code != GcmErrorCode.notFound ||
            cause is! BridgeCallException ||
            !cause.message.split('\n').any((line) {
              final message = line.trim().toLowerCase();
              return message.endsWith('no such image: ${name.toLowerCase()}') ||
                  message ==
                      'image with reference ${name.toLowerCase()} not found';
            })) {
          rethrow;
        }
        return null;
      }
    }

    if (await resolve(imageId) == null) {
      return (
        result: ImageDeletionResult.deleted,
        reason: 'verifiedReplacement',
      );
    }
    if (reference != imageId && await resolve(reference) != imageId) {
      return (
        result: ImageDeletionResult.tagRemoved,
        reason: 'verifiedReplacement',
      );
    }
    return failure == GcmErrorCode.conflict.wireName
        ? (result: ImageDeletionResult.failed, reason: failure!)
        : (
            result: ImageDeletionResult.pending,
            reason: failure ?? 'stillPresent',
          );
  }

  /// Reads current conditions for a deletion or its read-only preview.
  Future<String> checkDeletion(
    String reference, {
    String? expectedImageId,
    String? expectedProject,
  }) => _checkDeletion(
    reference,
    expectedImageId: expectedImageId,
    expectedProject: expectedProject,
  );

  Future<String> _checkDeletion(
    String reference, {
    String? expectedImageId,
    String? expectedProject,
    void Function(ImageInspection image, String imageId)? onIdentity,
    void Function(String? project)? onProject,
  }) async {
    final parsed = validateImageReference(reference);
    final imageId = await _checkIdentity(
      parsed.reference,
      expectedImageId,
      expectedProject,
      onIdentity: onIdentity,
    );
    final retention = await _retention?.call(parsed.reference, imageId);
    onProject?.call(retention?.project);
    if (retention?.keep ?? false) {
      throw ImageDeletionBlocked(
        'keep',
        '镜像 ${parsed.reference}（$imageId）受项目保留记录保护。',
        hint: '通过 project_get 查询登记，再按记录 ID 显式解除保留。',
      );
    }
    return imageId;
  }

  Future<String> _checkIdentity(
    String reference,
    String? expectedImageId,
    String? expectedProject, {
    void Function(ImageInspection image, String imageId)? onIdentity,
  }) async {
    final ImageInspection image;
    try {
      image = await inspect(reference);
    } on GcmException catch (error) {
      if (expectedImageId == null || error.code != GcmErrorCode.notFound) {
        rethrow;
      }
      throw ImageDeletionBlocked('identityUnknown', '镜像 $reference 已无法解析。');
    }
    final imageId = requireImageId(image);
    onIdentity?.call(image, imageId);
    if (expectedImageId != null && imageId != expectedImageId) {
      throw ImageDeletionBlocked(
        'identityChanged',
        '镜像 $reference 的当前 ID 与已选择的镜像不符。',
      );
    }
    if (expectedProject != null &&
        image.labels['com.ghost233.project'] != expectedProject) {
      throw ImageDeletionBlocked('ownerChanged', '镜像 $reference 的项目归属已改变。');
    }
    return imageId;
  }

  /// Generates a fresh pull id for [pull] / [cancelPull].
  String newPullId() =>
      'pull-${++_pullCounter}-${DateTime.now().microsecondsSinceEpoch}';

  /// Pulls [reference] (validated name:tag; tag-less input defaults to
  /// `:latest`). [onProgress] receives bridge-throttled (~10 Hz) samples;
  /// pass a [pullId] from [newPullId] so [cancelPull] can target it.
  ///
  /// Cancel semantics (v1): [cancelPull] drops the local wait and this
  /// method completes with [ImagePullCancelled]; the runtime may finish
  /// the pull in the background (no server-side cancel route upstream).
  Future<ImagePullOutcome> pull({
    required String reference,
    String? platform,
    String? pullId,
    void Function(ImagePullProgress progress)? onProgress,
  }) async {
    final parsed = validateImageReference(reference);
    final normalizedPlatform = _validatePlatform(platform);
    final id = pullId ?? newPullId();
    StreamSubscription<BridgeImagePullEvent>? sub;
    if (onProgress != null) {
      sub = _bridge.imagePullEvents().where((e) => e.pullId == id).listen((
        event,
      ) {
        onProgress(
          ImagePullProgress(
            pullId: id,
            description: event.description,
            completedBytes: event.completedBytes,
            totalBytes: event.totalBytes,
            itemsDone: event.itemsDone,
            itemsTotal: event.itemsTotal,
          ),
        );
      });
    }
    try {
      final result = await _bridge.imagePull(
        pullId: id,
        reference: parsed.reference,
        platform: normalizedPlatform,
      );
      if (result['cancelled'] == true) {
        return const ImagePullCancelled();
      }
      _onChanged?.call();
      return ImagePullCompleted(ImageInfo.fromMap(result));
    } on BridgeCallException catch (e) {
      throw mapImageFailure(e, operation: 'pull', reference: parsed.reference);
    } finally {
      await sub?.cancel();
    }
  }

  /// Cancels the local wait for [pullId] (see [pull] for v1 semantics).
  Future<void> cancelPull(String pullId) => _bridge.imagePullCancel(pullId);
}

/// Feature-fingerprint classification of raw bridge error text for the
/// image domain (same approach as `mapContainerFailure`).
GcmException mapImageFailure(
  BridgeCallException error, {
  required String operation,
  String? reference,
}) {
  final message = error.message;
  final lower = message.toLowerCase();

  if (lower.contains('connection invalid') ||
      lower.contains('cannot connect') ||
      lower.contains('connection refused')) {
    return GcmException(
      GcmErrorCode.runtimeUnavailable,
      '容器运行时不可达，无法$operation镜像。',
      hint: '检查 Docker context、DOCKER_HOST 和所选引擎状态。',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('failed to decode')) {
    return GcmException(
      GcmErrorCode.versionMismatch,
      '镜像 $operation 时运行时返回了无法识别的数据格式。',
      hint: '核对 Docker CLI 与端点返回的数据格式。',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('permission denied')) {
    return GcmException(
      GcmErrorCode.permissionDenied,
      '镜像 $operation 权限不足。',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('timed out') ||
      lower.contains('timeout') ||
      lower.contains('deadline exceeded')) {
    return GcmException(
      GcmErrorCode.timeout,
      '镜像 $operation 超时：$message',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('not found') ||
      lower.contains('does not exist') ||
      lower.contains('no such')) {
    return GcmException(
      GcmErrorCode.notFound,
      '镜像 ${reference ?? ''} 不存在。',
      hint: operation == 'pull' ? '核对 name:tag 是否拼写正确。' : '列表可能已过期，请刷新。',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('conflict:') ||
      lower.contains('in use') ||
      lower.contains('being used') ||
      lower.contains('referenced')) {
    return GcmException(
      GcmErrorCode.conflict,
      message,
      source: 'cli',
      cause: error,
    );
  }
  return GcmException(
    GcmErrorCode.internal,
    '镜像 $operation 失败：$message',
    source: 'cli',
    cause: error,
  );
}

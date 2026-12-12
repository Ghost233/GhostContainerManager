/// Image domain service (T5, issue #20): list/inspect/delete/pull built on
/// the image-domain bridge seam.
///
/// Every entry point validates the reference before it crosses the bridge.
/// Docker checks runtime references when it removes the requested reference.
library;

// 公共命名参数 bridge 保持可见名。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import '../bridge/container_bridge.dart';
import 'errors.dart';
import 'image_archive.dart';
import 'image_deletion_audit.dart';
import 'image_models.dart';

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
  ImageService({required ContainerBridge bridge, this.deletionAudit})
    : _bridge = bridge,
      archives = ImageArchiveService(bridge);

  final ContainerBridge _bridge;
  final ImageArchiveService archives;
  final ImageDeletionAudit? deletionAudit;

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
    try {
      await _checkDeletion(
        reference,
        expectedImageId: imageId,
        expectedProject: project,
      );
      await verifyBeforeSubmit();
      await _checkIdentity(reference, imageId, project);
      await authorizeSubmission(() {
        final auditStatus = _recordHistory(
          path,
          reference,
          imageId,
          ImageDeletionResult.pending,
          'verifiedReplacement',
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
    return _finishHistorySubmission(path, reference, imageId, failure);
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
            limit: 1,
            offset: 0,
          )
          .entries
          .firstOrNull;
      if (last?['result'] == ImageDeletionResult.pending.name) {
        return _finishHistorySubmission(path, reference, imageId, null);
      }
    }
    return null;
  }

  ImageDeletionAuditStatus? _recordHistory(
    String path,
    String reference,
    String imageId,
    ImageDeletionResult result,
    String reason,
  ) => deletionAudit?.record(
    source: ImageDeletionSource.automaticHistory,
    project: path,
    reference: reference,
    imageId: imageId,
    result: result,
    reason: reason,
  );

  Future<({ImageDeletionResult result, String reason})>
  _finishHistorySubmission(
    String path,
    String reference,
    String imageId,
    String? failure,
  ) async {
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
      final receipt = deletionAudit?.settleHistorySubmission(
        path: path,
        reference: reference,
        imageId: imageId,
        result: observed.result,
        reason: observed.reason,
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
        if (error.code != GcmErrorCode.notFound) rethrow;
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
        platform: platform,
      );
      if (result['cancelled'] == true) {
        return const ImagePullCancelled();
      }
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

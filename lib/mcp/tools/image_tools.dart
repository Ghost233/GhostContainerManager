/// MCP `image_*` tool handlers (docs/spec/mcp-tools.md §3.2 镜像域, T5 /
/// issue #20).
///
/// image_pull is a synchronous long-operation tool: progress flows as MCP
/// progress notifications (extra.sendProgress, bridge-throttled ~10 Hz),
/// and client cancellation (extra.signal) drops the local wait via
/// ImageService.cancelPull.
///
/// Declarative metadata lives in lib/mcp/tool_catalog.dart (ADR-0001);
/// this module only binds handlers to registry entries.
library;

import 'dart:async';

import '../tool_catalog.dart';
import '../tool_registrar.dart';

import '../../services/errors.dart';
import '../../services/image_deletion_audit.dart';
import '../../services/image_models.dart';
import '../../services/image_service.dart';
import 'pagination.dart';
import 'system_tools.dart';

/// Registers the image tools on [service].
void registerImageTools(ToolRegistrar service, ImageService imageService) {
  registerCatalogTool(
    service,
    'image_list',
    callback: (args, extra) => guardToolCall(() async {
      final images = await imageService.listImages();
      // issue #31：稳定排序（reference 升序）后统一分页。
      final sorted = List.of(images)
        ..sort((a, b) => a.displayReference.compareTo(b.displayReference));
      final dangling = sorted.where((i) => i.isDangling).length;
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'images': slice.map((i) => i.toJson()).toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个镜像（悬空 $dangling 个），本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((i) => i.displayReference))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_inspect',
    callback: (args, extra) => guardToolCall(() async {
      final inspection = await imageService.inspect(
        args['reference'] as String,
      );
      return (
        data: <String, Object?>{'image': inspection.toJson()},
        summary:
            '镜像 ${inspection.reference}：${inspection.layers} 层，'
            '平台 ${inspection.platforms.join('、')}，'
            '环境变量 ${inspection.env.length} 项，'
            '入口 ${(inspection.entrypoint + inspection.cmd).join(' ')}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_delete',
    callback: (args, extra) => guardToolCall(() async {
      final reference = args['reference'] as String;
      final audit = await imageService.delete(
        reference,
        source: ImageDeletionSource.mcp,
      );
      final normalized = validateImageReference(reference).reference;
      return (
        data: <String, Object?>{
          'reference': normalized,
          'deleted': true,
          'auditStatus': ?audit?.name,
        },
        summary: '已删除镜像 $normalized（tag 已移除，未引用的层由 GC 回收）',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_delete_audit',
    callback: (args, extra) => guardToolCall(() async {
      final since = _auditTime(args['since'] as String?);
      final until = _auditTime(args['until'] as String?);
      if (since != null && until != null && since.isAfter(until)) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'since 必须早于或等于 until。',
        );
      }
      final page = listPageArguments(args);
      final result =
          imageService.deletionAudit?.query(
            since: since,
            until: until,
            project: args['project'] as String?,
            reference: args['reference'] as String?,
            imageId: args['imageId'] as String?,
            result: args['result'] as String?,
            limit: page.limit,
            offset: page.offset,
          ) ??
          (entries: <Map<String, Object?>>[], total: 0);
      return (
        data: <String, Object?>{
          'entries': result.entries,
          ...listPageEnvelope(
            total: result.total,
            returned: result.entries.length,
            offset: page.offset,
          ),
        },
        summary: '共 ${result.total} 条镜像删除审计，本页 ${result.entries.length} 条。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_pull',
    callback: (args, extra) => guardToolCall(() async {
      final pullId = imageService.newPullId();
      final abortSub = extra.signal.onAbort.listen((_) {
        unawaited(imageService.cancelPull(pullId));
      });
      try {
        var step = 0;
        var lastProgress = -1.0;
        final outcome = await imageService.pull(
          reference: args['reference'] as String,
          platform: args['platform'] as String?,
          pullId: pullId,
          onProgress: (progress) {
            if (extra.meta?['progressToken'] == null) return;
            final fraction = progress.fraction;
            final double nextProgress;
            final double? total;
            if (fraction != null) {
              if (fraction <= lastProgress) return;
              nextProgress = fraction;
              total = 1;
            } else {
              step += 1;
              final candidate = step.toDouble();
              nextProgress = candidate > lastProgress
                  ? candidate
                  : lastProgress + 1.0;
              total = null;
            }
            lastProgress = nextProgress;
            try {
              unawaited(
                extra
                    .sendProgress(
                      nextProgress,
                      total: total,
                      message:
                          progress.description ??
                          '${progress.completedBytes} 字节已拉取',
                    )
                    .catchError((Object _) {}),
              );
            } on StateError {
              // Client disconnected before pull finished.
            }
          },
        );
        switch (outcome) {
          case ImagePullCompleted(:final image):
            return (
              data: <String, Object?>{
                'reference': image.reference,
                'digest': image.digest,
                'sizeBytes': image.sizeBytes,
              },
              summary: '已拉取镜像 ${image.reference}（${image.digest ?? '-'}）',
            );
          case ImagePullCancelled():
            // Client-aborted pulls never see this result; a local cancel
            // surfaces as an explicit error.
            extra.signal.throwIfAborted();
            throw GcmException(
              GcmErrorCode.internal,
              '镜像拉取已取消',
              hint: '拉取未落盘完成；可重新发起 image_pull。',
            );
        }
      } finally {
        await abortSub.cancel();
      }
    }),
  );
  registerCatalogTool(
    service,
    'image_save',
    callback: (args, extra) => guardToolCall(() async {
      extra.signal.throwIfAborted();
      final receipt = await imageService.archives.save(
        args['reference'] as String,
        args['path'] as String,
      );
      return (
        data: receipt,
        summary: '已通过 ${receipt['context']} 导出镜像（${receipt['bytes']} 字节）。',
      );
    }),
  );
  registerCatalogTool(
    service,
    'image_load',
    callback: (args, extra) => guardToolCall(() async {
      extra.signal.throwIfAborted();
      final receipt = await imageService.archives.load(
        args['path'] as String,
        expectedSha256: args['expectedSha256'] as String,
        confirmTagChanges: args['confirmTagChanges'] as bool,
      );
      return (
        data: receipt,
        summary: 'SHA-256 已校验；Docker context ${receipt['context']} 导入成功，未启动容器。',
      );
    }),
  );
  registerCatalogTool(
    service,
    'image_archive_checksum',
    callback: (args, extra) => guardToolCall(() async {
      extra.signal.throwIfAborted();
      final path = args['path'] as String;
      final digest = await imageService.archives.checksum(path);
      return (
        data: <String, Object?>{'path': path, 'sha256': digest},
        summary: '镜像归档 $path 的 SHA-256 为 $digest。',
      );
    }),
  );
}

DateTime? _auditTime(String? input) {
  if (input == null) return null;
  final match = _auditTimestamp.firstMatch(input);
  if (match != null) {
    final year = int.parse(match[1]!);
    final month = int.parse(match[2]!);
    final day = int.parse(match[3]!);
    final date = DateTime.utc(year, month, day);
    if (date.month == month && date.day == day) {
      return DateTime.parse(input.toUpperCase());
    }
  }
  throw const GcmException(
    GcmErrorCode.invalidArgument,
    '审计时间必须为含时区的 RFC 3339 时间。',
  );
}

final _auditTimestamp = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})[Tt](?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d'
  r'(?:\.\d+)?(?:[Zz]|[+-](?:[01]\d|2[0-3]):[0-5]\d)$',
);

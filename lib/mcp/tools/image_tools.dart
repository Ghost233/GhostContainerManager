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
import '../../services/resource_protection.dart';
import 'pagination.dart';
import 'system_tools.dart';

/// Registers the image tools on [service].
void registerImageTools(
  ToolRegistrar service,
  ImageService imageService, {
  ReadResourceProtection? readProtection,
}) {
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
      final reference = args['reference'] as String;
      final normalized = validateImageReference(reference).reference;
      final raw = await imageService.inspectImage(reference);
      final inspection = _inspectionFromRaw(normalized, raw);
      return (
        data: <String, Object?>{'image': inspection.toJson(), 'raw': raw},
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
    callback: (args, extra) =>
        guardToolCall(() async => _queryDeletionAudit(imageService, args)),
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

  registerCatalogTool(
    service,
    'image_build',
    callback: (args, extra) => guardToolCall(() async {
      extra.signal.throwIfAborted();
      final timeoutSeconds = args['timeoutSeconds'] as int?;
      final buildArgs =
          (args['buildArgs'] as Map?)?.map(
            (key, value) => MapEntry(key as String, value as String),
          ) ??
          const <String, String>{};
      final result = await imageService.buildImage(
        contextDir: args['contextDir'] as String,
        dockerfile: args['dockerfile'] as String?,
        tag: args['tag'] as String?,
        buildArgs: buildArgs,
        target: args['target'] as String?,
        noCache: args['noCache'] == true,
        platform: args['platform'] as String?,
        timeout: timeoutSeconds == null
            ? null
            : Duration(seconds: timeoutSeconds),
      );
      return (
        data: result.toJson(),
        summary:
            '镜像构建完成${result.tag != null ? '（${result.tag}）' : ''}'
            '，exit ${result.exitCode}'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_tag',
    callback: (args, extra) => guardToolCall(() async {
      final source = args['source'] as String;
      final target = args['target'] as String;
      await imageService.tagImage(source, target);
      final normalizedSource = validateImageReference(source).reference;
      final normalizedTarget = validateImageReference(target).reference;
      return (
        data: <String, Object?>{
          'source': normalizedSource,
          'target': normalizedTarget,
          'tagged': true,
        },
        summary: '已将镜像 $normalizedSource 标记为 $normalizedTarget。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_push',
    callback: (args, extra) => guardToolCall(() async {
      extra.signal.throwIfAborted();
      final timeoutSeconds = args['timeoutSeconds'] as int?;
      final result = await imageService.pushImage(
        args['reference'] as String,
        timeout: timeoutSeconds == null
            ? null
            : Duration(seconds: timeoutSeconds),
      );
      return (
        data: result.toJson(),
        summary:
            '镜像 ${result.reference} 推送完成（exit ${result.exitCode}）'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_history',
    callback: (args, extra) => guardToolCall(() async {
      final reference = args['reference'] as String;
      final normalized = validateImageReference(reference).reference;
      final layers = await imageService.historyImage(reference);
      return (
        data: <String, Object?>{
          'reference': normalized,
          'layers': layers.map((l) => l.toJson()).toList(growable: false),
        },
        summary: '镜像 $normalized 共 ${layers.length} 层构建历史。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_prune',
    callback: (args, extra) => guardToolCall(() async {
      final ImagePruneResult result;
      try {
        result = await imageService.pruneImages(
          all: args['all'] == true,
          filters:
              (args['filters'] as List?)?.cast<String>() ?? const <String>[],
          readProtection: readProtection,
        );
      } on ImageDeletionBlocked catch (blocked) {
        throw _ImagePruneBlockedException(blocked);
      }
      return (
        data: result.toJson(),
        summary:
            '镜像清理完成：取消标签 ${result.untagged.length} 项，删除 ${result.deleted.length} 项'
            '${result.reclaimedBytes != null ? '，回收 ${result.reclaimedBytes} 字节' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'image_deletion_audit',
    callback: (args, extra) => guardToolCall(
      () async => _queryDeletionAudit(imageService, args, extended: true),
    ),
  );
}

({Map<String, Object?> data, String summary}) _queryDeletionAudit(
  ImageService imageService,
  Map<String, Object?> args, {
  bool extended = false,
}) {
  final since = _auditTime(args['since'] as String?);
  final until = _auditTime(args['until'] as String?);
  ImageDeletionSource? source;
  if (extended) {
    final sourceArg = args['source'] as String?;
    if (sourceArg != null) {
      source = ImageDeletionSource.values.asNameMap()[sourceArg];
      if (source == null) {
        throw GcmException(
          GcmErrorCode.invalidArgument,
          '未知的删除审计来源：$sourceArg。',
        );
      }
    }
  }
  final page = listPageArguments(args);
  final result = imageService.queryDeletionAudit(
    since: since,
    until: until,
    project: args['project'] as String?,
    reference: args['reference'] as String?,
    imageId: args['imageId'] as String?,
    result: args['result'] as String?,
    source: source,
    includeEngineId: extended && args['includeEngineId'] == true,
    limit: page.limit,
    offset: page.offset,
  );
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
}

ImageInspection _inspectionFromRaw(String reference, Map<String, Object?> raw) {
  final isDockerShape =
      raw.containsKey('Id') ||
      raw.containsKey('Config') ||
      raw.containsKey('RootFS') ||
      raw.containsKey('Size') ||
      raw.containsKey('Os') ||
      raw.containsKey('Architecture');
  if (!isDockerShape && raw.containsKey('reference')) {
    return ImageInspection.fromMap(raw);
  }
  final config = raw['Config'] is Map
      ? (raw['Config']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final rootFs = raw['RootFS'] is Map
      ? (raw['RootFS']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final os = raw['Os'] as String?;
  final arch = raw['Architecture'] as String?;
  final platforms = <String>[
    if (os != null && os.isNotEmpty && arch != null && arch.isNotEmpty)
      '$os/$arch'
    else if (os != null && os.isNotEmpty)
      os
    else if (arch != null && arch.isNotEmpty)
      arch,
  ];
  final exposed = config['ExposedPorts'] is Map
      ? (config['ExposedPorts']! as Map).keys
            .map((k) => '$k')
            .toList(growable: false)
      : const <String>[];
  return ImageInspection.fromMap(<String, Object?>{
    'reference': reference,
    'digest': raw['Id'] ?? raw['digest'],
    'sizeBytes': raw['Size'] ?? raw['sizeBytes'],
    'layers': rootFs['Layers'] is List
        ? (rootFs['Layers']! as List).length
        : (raw['layers'] ?? 0),
    'platforms': platforms.isNotEmpty ? platforms : raw['platforms'],
    'config': <String, Object?>{
      'env': config['Env'] ?? const <Object?>[],
      'entrypoint': config['Entrypoint'] ?? const <Object?>[],
      'cmd': config['Cmd'] ?? const <Object?>[],
      'exposedPorts': exposed,
      'labels': config['Labels'] ?? const <String, Object?>{},
    },
  });
}

class _ImagePruneBlockedException extends GcmException {
  _ImagePruneBlockedException(ImageDeletionBlocked blocked)
    : reason = blocked.reason,
      super(
        blocked.code,
        blocked.message,
        hint: blocked.hint,
        source: blocked.source,
        cause: blocked,
        auditStatus: blocked.auditStatus,
      );

  final String reason;

  @override
  Map<String, Object?> toWire() {
    final wire = super.toWire();
    (wire['error']! as Map<String, Object?>)['details'] = <String, Object?>{
      'reason': reason,
    };
    return wire;
  }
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

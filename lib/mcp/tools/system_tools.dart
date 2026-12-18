/// MCP `system_*` tool handlers (docs/spec/mcp-tools.md §3.3).
///
/// Two-layer error model (§5): protocol errors stay in JSON-RPC; tool
/// execution failures return `CallToolResult(isError: true)` whose content
/// and structuredContent carry `{error: {code, message, hint?, source?}}`.
///
/// Declarative metadata (title/description/schemas/annotations) lives in the
/// single registry lib/mcp/tool_catalog.dart (ADR-0001); this module only
/// binds handlers to entries via [registerCatalogTool].
library;

import 'dart:convert';

import 'package:mcp_dart/mcp_dart.dart';

import '../tool_catalog.dart';
import '../tool_registrar.dart';

import '../../services/compose_service.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../services/system_parser.dart';
import '../../services/system_service.dart';
import 'pagination.dart';

CallToolResult _toolErrorResult(Map<String, Object?> wire) => CallToolResult(
  content: [TextContent(text: jsonEncode(wire))],
  isError: true,
  structuredContent: wire,
);

CallToolResult _mapFailure(Object error) {
  if (error is GcmException) return _toolErrorResult(error.toWire());
  return _toolErrorResult(
    GcmException(GcmErrorCode.internal, '未预期的内部错误', cause: error).toWire(),
  );
}

/// Wraps a service call into a [CallToolResult], applying the tool-error
/// layer of the two-layer error model. The success path returns a
/// human-readable summary followed by the JSON-encoded structured payload so
/// content-only MCP clients see full data while keeping structuredContent
/// unchanged. Also imported by the other tool domains — keep signature stable.
Future<CallToolResult> guardToolCall(
  Future<({Map<String, Object?> data, String summary})> Function() body,
) async {
  try {
    final (:data, :summary) = await body();
    final encoded = jsonEncode(data);
    final text = summary.isEmpty ? encoded : '$summary\n$encoded';
    return CallToolResult(
      content: [TextContent(text: text)],
      structuredContent: data,
    );
  } catch (e) {
    return _mapFailure(e);
  }
}

String _versionText(RuntimeVersion? v) => v?.toString() ?? '-';

/// Registers the system domain tools on [service].
void registerSystemTools(
  ToolRegistrar service,
  SystemService systemService, {
  ContainerService? containerService,
  ComposeService? composeService,
  Future<void> Function({required bool all, required bool volumes})? guardPrune,
}) {
  registerCatalogTool(
    service,
    'system_status',
    callback: (args, extra) => guardToolCall(() async {
      final info = await systemService.status();
      final data = info.toJson();
      if (containerService != null && info.readiness.ready) {
        final engineId = await containerService.readEngineId();
        if (engineId != null) data['engineId'] = engineId;
      }
      if (info.readiness.ready) {
        try {
          final envInfo = await systemService.info();
          final context = envInfo.context;
          if (context != null && context.isNotEmpty) {
            data['context'] = context;
          }
          final composeVersion = envInfo.composeVersion;
          if (composeVersion != null && composeVersion.isNotEmpty) {
            data['composeVersion'] = composeVersion;
          }
          final engine = envInfo.engine;
          final engineId = engine.id;
          if (!data.containsKey('engineId') &&
              engineId != null &&
              engineId.isNotEmpty &&
              engineId == engineId.trim()) {
            data['engineId'] = engineId;
          }
          final engineMap = <String, Object?>{
            'name': ?engine.name,
            'serverVersion': ?engine.serverVersion,
            'os': ?engine.operatingSystem,
            'osType': ?engine.osType,
            'architecture': ?engine.architecture,
            'kernelVersion': ?engine.kernelVersion,
            'ncpu': ?engine.cpus,
            'memTotal': ?engine.memoryTotalBytes,
            'driver': ?engine.storageDriver,
          };
          if (engineMap.isNotEmpty) {
            data['engine'] = engineMap;
          }
        } on Object {
          // Best-effort enrichment; readiness status remains authoritative.
        }
      }
      if (composeService != null &&
          info.readiness.level != ReadinessLevel.notInstalled) {
        try {
          final compose = await composeService.detect();
          data['compose'] = <String, Object?>{
            'installed': compose.installed,
            'detail': compose.detail,
          };
        } on Object {
          // Best-effort enrichment; readiness status remains authoritative.
        }
      }
      return (
        data: data,
        summary:
            '运行时级别 ${info.readiness.level.name}（ready=${info.readiness.ready}，'
            'versionSupported=${info.readiness.versionSupported}）；'
            'CLI ${_versionText(info.readiness.cliVersion)} / '
            'Engine ${_versionText(info.readiness.apiServerVersion)}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_start',
    callback: (args, extra) => guardToolCall(() async {
      final result = await systemService.start();
      return (
        data: result.toJson(),
        summary:
            'Docker 端点已连接（耗时 ${result.startupMs} ms，'
            '就绪级别 ${result.readiness.level.name}）',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_stop',
    callback: (args, extra) => guardToolCall(() async {
      final result = await systemService.stop();
      return (
        data: result.toJson(),
        summary: '运行时已停止（连带停止 ${result.containersStopped} 个运行中容器）',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_df',
    callback: (args, extra) => guardToolCall(() async {
      final verbose = args['verbose'] == true;
      final SystemDiskUsage usage;
      try {
        usage = await systemService.diskUsage(verbose: verbose);
      } on Object {
        return (
          data: const <String, Object?>{'available': false},
          summary: '无法读取 Docker 磁盘占用统计',
        );
      }
      final hasEntries = usage.entries.isNotEmpty;
      final available = hasEntries || usage.raw != null;
      if (!available) {
        return (
          data: const <String, Object?>{'available': false},
          summary: '无法读取 Docker 磁盘占用统计',
        );
      }
      final images = usage.images;
      final containers = usage.containers;
      final volumes = usage.volumes;
      final buildCache = usage.buildCache;
      final data = <String, Object?>{
        'available': true,
        if (hasEntries) ...<String, Object?>{
          'totalBytes': usage.totalSizeBytes,
          'imagesBytes': ?images?.sizeBytes,
          'containersBytes': ?containers?.sizeBytes,
          'volumesBytes': ?volumes?.sizeBytes,
          'buildCacheBytes': ?buildCache?.sizeBytes,
          'reclaimableBytes': usage.totalReclaimableBytes,
          'totalSizeBytes': usage.totalSizeBytes,
          'totalReclaimableBytes': usage.totalReclaimableBytes,
          'images': ?images?.toJson(),
          'containers': ?containers?.toJson(),
          'volumes': ?volumes?.toJson(),
          'buildCache': ?buildCache?.toJson(),
          'entries': usage.entries
              .map((entry) => entry.toJson())
              .toList(growable: false),
        },
        if (usage.verbose) 'verbose': true,
        'raw': ?usage.raw,
      };
      return (
        data: data,
        summary: hasEntries
            ? 'Docker 磁盘占用：总计 ${usage.totalSizeBytes} 字节'
                  '（镜像 ${images?.sizeBytes ?? '-'}、'
                  '容器 ${containers?.sizeBytes ?? '-'}、'
                  '本地卷 ${volumes?.sizeBytes ?? '-'}、'
                  '构建缓存 ${buildCache?.sizeBytes ?? '-'}，'
                  '可回收 ${usage.totalReclaimableBytes} 字节）'
            : '已读取 Docker 详细磁盘占用信息（verbose）。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_info',
    callback: (args, extra) => guardToolCall(() async {
      final info = await systemService.info();
      return (
        data: info.toJson(),
        summary:
            'Docker 引擎信息：context=${info.context ?? '-'}，'
            'Compose=${info.composeVersion ?? '-'}，'
            '版本=${info.engine.serverVersion ?? '-'}，'
            '容器=${info.engine.containersRunning}/${info.engine.containersTotal}，'
            '镜像=${info.engine.images}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_context_list',
    callback: (args, extra) => guardToolCall(() async {
      final contexts = await systemService.listContexts();
      final sorted = List.of(contexts)
        ..sort((a, b) => a.name.compareTo(b.name));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'contexts': slice.map((c) => c.toJson()).toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个 Docker context，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((c) => c.current ? '${c.name}*' : c.name))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_prune',
    callback: (args, extra) => guardToolCall(() async {
      final result = await systemService.pruneSystem(
        all: args['all'] == true,
        volumes: args['volumes'] == true,
        filters: (args['filters'] as List?)?.cast<String>() ?? const <String>[],
        guardPrune: guardPrune,
      );
      return (
        data: result.toJson(),
        summary:
            'Docker 系统清理完成：移除 ${result.deletedItems.length} 项'
            '${result.reclaimedBytes != null ? '，回收 ${result.reclaimedBytes} 字节' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'system_builder_prune',
    callback: (args, extra) => guardToolCall(() async {
      final result = await systemService.builderPrune(
        all: args['all'] == true,
        filters: (args['filters'] as List?)?.cast<String>() ?? const <String>[],
      );
      return (
        data: result.toJson(),
        summary:
            '构建缓存清理完成：移除 ${result.deletedCaches.length} 项'
            '${result.reclaimedBytes != null ? '，回收 ${result.reclaimedBytes} 字节' : ''}。',
      );
    }),
  );
}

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
import '../../services/project_service.dart';
import '../../services/system_parser.dart';
import '../../services/system_service.dart';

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
  ProjectService? projectService,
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

  if (projectService != null) {
    registerCatalogTool(
      service,
      'system_df',
      callback: (args, extra) => guardToolCall(() async {
        final totalBytes = await projectService.diskUsageBytes();
        final breakdown = await projectService.reclamationDiskUsage();
        final available =
            totalBytes != null ||
            breakdown.images != null ||
            breakdown.volumes != null;
        return (
          data: <String, Object?>{
            'available': available,
            'totalBytes': ?totalBytes,
            'imagesBytes': ?breakdown.images,
            'volumesBytes': ?breakdown.volumes,
          },
          summary: available
              ? 'Docker 磁盘占用：总计 ${totalBytes ?? '-'} 字节'
                    '（镜像 ${breakdown.images ?? '-'} 字节，'
                    '本地卷 ${breakdown.volumes ?? '-'} 字节）'
              : '无法读取 Docker 磁盘占用统计',
        );
      }),
    );
  }
}

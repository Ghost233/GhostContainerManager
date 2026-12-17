/// MCP `system` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

/// Declarative catalog entries for the `system` domain.
final List<ToolCatalogEntry> systemCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'system_status',
    domain: 'system',
    title: 'Runtime Status',
    description:
        '返回 Docker 端点连接状态、CLI 与 Engine 版本、资源计数，以及可用的引擎 ID 与 Compose 插件探测结果；'
        '不按引擎品牌或固定大版本设门槛。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'level': const JsonString(
          description: '就绪级别',
          enumValues: ['notInstalled', 'serviceNotRunning', 'ready'],
        ),
        'ready': const JsonBoolean(),
        'versionSupported': const JsonBoolean(
          description: 'Docker CLI 是否可用；具体操作以端点实际能力为准',
        ),
        'cliVersion': const JsonString(),
        'apiServerVersion': const JsonString(),
        'installPath': const JsonString(),
        'detail': const JsonString(),
        'status': const JsonString(description: 'Engine 状态，如 running'),
        'appRoot': const JsonString(),
        'installRoot': const JsonString(),
        'resources': const JsonObject(),
        'engineId': const JsonString(description: '当前 Docker daemon 报告的引擎 ID'),
        'compose': const JsonObject(
          description: 'Docker Compose 插件探测结果',
          properties: <String, JsonSchema>{
            'installed': JsonBoolean(),
            'detail': JsonString(),
          },
          required: ['installed', 'detail'],
        ),
      },
      required: ['level', 'ready', 'versionSupported'],
    ),
    annotations: readOnlyAnnotations('Runtime Status'),
  ),
  ToolCatalogEntry(
    name: 'system_start',
    domain: 'system',
    title: 'Start Runtime',
    description: '检查当前 Docker 端点是否已连接；引擎须在外部启动，不执行品牌专用启动命令。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'status': const JsonString(description: '启动后守护进程状态，如 running'),
        'startupMs': const JsonInteger(
          description: '从 CLI 调用到 Docker 端点应答的耗时（毫秒）',
        ),
        'level': const JsonString(),
        'ready': const JsonBoolean(),
        'detail': const JsonString(),
      },
      required: ['status', 'level', 'ready'],
    ),
    annotations: catalogAnnotations('Start Runtime', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'system_stop',
    domain: 'system',
    title: 'Stop Runtime',
    description: 'Docker 兼容接口没有通用的引擎停止命令，本工具返回明确的不支持错误；通过引擎自身入口管理。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'status': const JsonString(description: '停止后守护进程状态，如 stopped'),
        'containersStopped': const JsonInteger(
          description: '随停止一并停下的运行中容器数（尽力统计）',
        ),
      },
      required: ['status', 'containersStopped'],
    ),
    annotations: catalogAnnotations(
      'Stop Runtime',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'system_df',
    domain: 'system',
    title: 'Docker Disk Usage',
    description:
        '读取当前 Docker 引擎的磁盘占用摘要（总字节数及镜像/本地卷汇总）。'
        '仅汇总当前后端已提供的 docker system df 字节数；无法读取时 available 为 false。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'available': JsonBoolean(description: '是否成功读取到至少一项磁盘占用统计'),
        'totalBytes': JsonInteger(description: 'Docker system df 汇总总字节数'),
        'imagesBytes': JsonInteger(description: '镜像类别占用总字节数'),
        'volumesBytes': JsonInteger(description: '本地卷类别占用总字节数'),
      },
      required: ['available'],
    ),
    annotations: readOnlyAnnotations('Docker Disk Usage'),
  ),
];

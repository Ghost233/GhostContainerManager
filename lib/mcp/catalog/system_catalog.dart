/// MCP `system` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

const _diskUsageEntrySchema = JsonObject(
  properties: <String, JsonSchema>{
    'type': JsonString(
      description: '资源类别名（如 Images、Containers、Local Volumes、Build Cache）',
    ),
    'totalCount': JsonInteger(),
    'active': JsonInteger(),
    'sizeBytes': JsonInteger(),
    'sizeLabel': JsonString(),
    'reclaimableBytes': JsonInteger(),
    'reclaimableLabel': JsonString(),
    'sharedSizeBytes': JsonInteger(),
    'uniqueSizeBytes': JsonInteger(),
  },
  required: ['type', 'sizeLabel', 'reclaimableLabel'],
);

const _dockerFiltersProperty = JsonArray(
  description: '可选 Docker --filter key=value 过滤条件数组（如 until=24h）',
  items: JsonString(minLength: 1),
);

/// Declarative catalog entries for the `system` domain.
final List<ToolCatalogEntry> systemCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'system_status',
    domain: 'system',
    title: 'Runtime Status',
    description:
        '返回 Docker 端点连接状态、CLI 与 Engine 版本、资源计数，以及可用的引擎 ID、当前 context、'
        'Compose 插件探测/版本与扩展引擎信息（os/architecture/ncpu/memTotal/driver）；'
        '不按引擎品牌或固定大版本设门槛。扩展探测失败时自动省略，不影响就绪状态返回。',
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
        'context': const JsonString(description: '当前活动的 Docker context 名称'),
        'composeVersion': const JsonString(description: 'Docker Compose 插件版本号'),
        'engine': const JsonObject(
          description: '扩展的 docker info 引擎信息（可用字段）',
          properties: <String, JsonSchema>{
            'name': JsonString(),
            'serverVersion': JsonString(),
            'os': JsonString(),
            'osType': JsonString(),
            'architecture': JsonString(),
            'kernelVersion': JsonString(),
            'ncpu': JsonInteger(),
            'memTotal': JsonInteger(),
            'driver': JsonString(),
          },
        ),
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
        '通过 docker system df 读取当前 Docker 引擎的磁盘占用摘要与分类明细'
        '（images、containers、volumes、buildCache 及可回收空间 reclaimableBytes），'
        '并保留 available/totalBytes/imagesBytes/volumesBytes 兼容字段。'
        'verbose=true 时透传原始 --verbose JSON 对象；无法读取时 available 为 false。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'verbose': JsonBoolean(
          description: '是否启用 docker system df --verbose 返回详细原始对象',
          defaultValue: false,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'available': JsonBoolean(description: '是否成功读取到磁盘占用统计'),
        'totalBytes': JsonInteger(description: 'Docker system df 汇总总字节数'),
        'imagesBytes': JsonInteger(description: '镜像类别占用总字节数'),
        'containersBytes': JsonInteger(description: '容器类别占用总字节数'),
        'volumesBytes': JsonInteger(description: '本地卷类别占用总字节数'),
        'buildCacheBytes': JsonInteger(description: '构建缓存类别占用总字节数'),
        'reclaimableBytes': JsonInteger(description: '合计可回收字节数'),
        'totalSizeBytes': JsonInteger(description: '汇总总字节数（与 totalBytes 同值）'),
        'totalReclaimableBytes': JsonInteger(
          description: '合计可回收字节数（与 reclaimableBytes 同值）',
        ),
        'images': _diskUsageEntrySchema,
        'containers': _diskUsageEntrySchema,
        'volumes': _diskUsageEntrySchema,
        'buildCache': _diskUsageEntrySchema,
        'entries': JsonArray(items: _diskUsageEntrySchema),
        'verbose': JsonBoolean(),
        'raw': JsonObject(description: 'verbose 模式返回非汇总 JSON 对象时的原始数据'),
      },
      required: ['available'],
    ),
    annotations: readOnlyAnnotations('Docker Disk Usage'),
  ),
  ToolCatalogEntry(
    name: 'system_info',
    domain: 'system',
    title: 'Docker System Info',
    description: '只读返回当前活动的 Docker context、Compose 插件版本及解析后的 docker info 引擎详情（OS/架构/CPU/内存/存储驱动/计数）。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'context': JsonString(description: '当前活动的 Docker context 名称'),
        'composeVersion': JsonString(description: 'Docker Compose 插件版本号'),
        'engine': JsonObject(
          properties: <String, JsonSchema>{
            'id': JsonString(),
            'name': JsonString(),
            'serverVersion': JsonString(),
            'operatingSystem': JsonString(),
            'osType': JsonString(),
            'architecture': JsonString(),
            'kernelVersion': JsonString(),
            'cpus': JsonInteger(),
            'memoryTotalBytes': JsonInteger(),
            'storageDriver': JsonString(),
            'dockerRootDir': JsonString(),
            'containersTotal': JsonInteger(),
            'containersRunning': JsonInteger(),
            'containersPaused': JsonInteger(),
            'containersStopped': JsonInteger(),
            'images': JsonInteger(),
          },
          required: [
            'containersTotal',
            'containersRunning',
            'containersPaused',
            'containersStopped',
            'images',
          ],
        ),
      },
      required: ['engine'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Docker System Info'),
  ),
  ToolCatalogEntry(
    name: 'system_context_list',
    domain: 'system',
    title: 'List Docker Contexts',
    description:
        '只读列出已配置的 Docker contexts（docker context ls --format json），包含名称、是否当前激活、描述与端点。'
        '结果按 name 升序；分页：limit（默认 50，上限 500）+ offset（默认 0）。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'contexts': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'name': JsonString(),
              'current': JsonBoolean(),
              'description': JsonString(),
              'dockerEndpoint': JsonString(),
              'error': JsonString(),
              'stackOrchestrator': JsonString(),
            },
            required: ['name', 'current', 'description', 'dockerEndpoint'],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['contexts', ...listPageRequired],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('List Docker Contexts'),
  ),
  ToolCatalogEntry(
    name: 'system_prune',
    domain: 'system',
    title: 'Prune Docker System',
    description:
        '显式清理未使用的 Docker 数据（docker system prune --force）。'
        'all 与 volumes 均默认 false；警告：volumes=true 会永久删除未使用的本地匿名卷数据，'
        'all=true 会删除所有未被容器引用的镜像（含非悬空镜像）。属于破坏性批量操作，调用前须与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'all': JsonBoolean(
          description: '是否同时清理所有未被容器引用的镜像（默认 false，仅悬空镜像）',
          defaultValue: false,
        ),
        'volumes': JsonBoolean(
          description: '是否同时清理未使用的本地匿名卷（默认 false；开启将永久删除卷数据）',
          defaultValue: false,
        ),
        'filters': _dockerFiltersProperty,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'deletedContainers': JsonArray(items: JsonString()),
        'deletedNetworks': JsonArray(items: JsonString()),
        'deletedImages': JsonArray(items: JsonString()),
        'deletedVolumes': JsonArray(items: JsonString()),
        'deletedBuildCache': JsonArray(items: JsonString()),
        'deletedItems': JsonArray(items: JsonString()),
        'reclaimedBytes': JsonInteger(),
        'rawOutput': JsonString(),
      },
      required: [
        'deletedContainers',
        'deletedNetworks',
        'deletedImages',
        'deletedVolumes',
        'deletedBuildCache',
        'deletedItems',
        'rawOutput',
      ],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Prune Docker System',
      destructive: true,
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'system_builder_prune',
    domain: 'system',
    title: 'Prune Docker Build Cache',
    description:
        '显式清理 Docker 构建缓存（docker builder prune --force）。'
        'all 默认 false（仅清理悬空构建缓存）；all=true 清理全部未使用的构建缓存。'
        '属于破坏性操作，调用前请与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'all': JsonBoolean(
          description: '是否清理全部构建缓存（默认 false，仅悬空缓存）',
          defaultValue: false,
        ),
        'filters': _dockerFiltersProperty,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'deletedCaches': JsonArray(items: JsonString()),
        'reclaimedBytes': JsonInteger(),
        'rawOutput': JsonString(),
      },
      required: ['deletedCaches', 'rawOutput'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Prune Docker Build Cache',
      destructive: true,
      idempotent: false,
    ),
  ),
];

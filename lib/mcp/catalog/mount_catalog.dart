/// MCP `mount` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

const _volumeInfoOutput = JsonObject(
  properties: <String, JsonSchema>{
    'name': JsonString(),
    'driver': JsonString(),
    'mountpoint': JsonString(),
    'scope': JsonString(),
    'createdAt': JsonString(),
    'labels': JsonObject(additionalProperties: JsonString()),
    'options': JsonObject(additionalProperties: JsonString()),
    'nativeId': JsonString(),
    'usedBy': JsonArray(
      items: JsonObject(
        properties: <String, JsonSchema>{
          'containerId': JsonString(),
          'destination': JsonString(),
          'readOnly': JsonBoolean(),
        },
        required: ['containerId', 'destination', 'readOnly'],
        additionalProperties: false,
      ),
    ),
  },
  required: ['name', 'driver', 'labels', 'options', 'usedBy'],
  additionalProperties: false,
);

/// Declarative catalog entries for the `mount` domain.
final List<ToolCatalogEntry> mountCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'mount_list',
    domain: 'mount',
    title: 'List Mounts',
    description:
        '聚合所有容器（含已停止）的挂载配置，按主机源路径归组。'
        '每个挂载给出类型（bind/volume/tmpfs）、主机路径与使用它的容器及容器内目标路径。'
        '结果按 name 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'mounts': const JsonArray(),
        ...listPageOutputProperties,
      },
      required: ['mounts', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Mounts'),
  ),
  ToolCatalogEntry(
    name: 'mount_inspect',
    domain: 'mount',
    title: 'Inspect Mount',
    description:
        '查看单个挂载的详情（按 mount_list 返回的 name，即主机源路径'
        '或 tmpfs:<目标路径>）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(description: '挂载名（主机源路径或 tmpfs:<目标路径>）'),
      },
      required: ['name'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(),
        'type': JsonString(),
        'source': JsonString(),
        'readOnly': JsonBoolean(),
        'usedBy': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'containerId': JsonString(),
              'destination': JsonString(),
              'readOnly': JsonBoolean(),
            },
            required: ['containerId', 'destination', 'readOnly'],
            additionalProperties: false,
          ),
        ),
      },
      required: ['name', 'type', 'readOnly', 'usedBy'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Inspect Mount'),
  ),
  ToolCatalogEntry(
    name: 'mount_volume_list',
    domain: 'mount',
    title: 'List Docker Volumes',
    description:
        '列出当前 Docker 引擎的全部命名卷（含未挂载/孤立卷）及当前容器引用、driver 与 nativeId。'
        '结果按 name 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'volumes': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'name': JsonString(),
              'type': JsonString(),
              'source': JsonString(),
              'driver': JsonString(),
              'nativeId': JsonString(),
              'readOnly': JsonBoolean(),
              'usedBy': JsonArray(items: JsonObject()),
            },
            required: ['name', 'type', 'readOnly', 'usedBy'],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['volumes', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Docker Volumes'),
  ),
  ToolCatalogEntry(
    name: 'mount_volume_create',
    domain: 'mount',
    title: 'Create Docker Volume',
    description: '创建 Docker 命名卷（docker volume create），创建后返回卷的完整元数据。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(
          description: '命名卷名称（以字母或数字开头，仅含字母、数字、.、_ 或 -）',
          minLength: 1,
        ),
        'driver': JsonString(description: '可选卷驱动（如 local）', minLength: 1),
        'labels': JsonObject(
          description: '可选卷标签键值对象',
          additionalProperties: JsonString(),
        ),
        'opts': JsonObject(
          description: '可选卷驱动参数键值对象（--opt key=value）',
          additionalProperties: JsonString(),
        ),
      },
      required: ['name'],
      additionalProperties: false,
    ),
    outputSchema: _volumeInfoOutput,
    annotations: catalogAnnotations('Create Docker Volume', idempotent: false),
  ),
  ToolCatalogEntry(
    name: 'mount_volume_inspect',
    domain: 'mount',
    title: 'Inspect Docker Volume',
    description: '只读查看单个 Docker 命名卷的完整元数据（docker volume inspect），含驱动、挂载点、标签、选项、nativeId 与当前使用容器。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(description: '命名卷名称', minLength: 1),
      },
      required: ['name'],
      additionalProperties: false,
    ),
    outputSchema: _volumeInfoOutput,
    annotations: readOnlyAnnotations('Inspect Docker Volume'),
  ),
  ToolCatalogEntry(
    name: 'mount_volume_delete',
    domain: 'mount',
    title: 'Delete Docker Volume',
    description:
        '删除单个 Docker 命名卷（docker volume rm）。'
        '删除前检查容器引用、内置角色标签及项目/Kubernetes 保护记录（builtin/inUse/retained），受保护或正在使用的卷将被阻止。'
        '属于破坏性操作，将永久丢失卷内数据，调用前请与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(description: '命名卷名称', minLength: 1),
        'force': JsonBoolean(
          description: '是否强制删除（缺失时幂等返回；不绕过在用/受保护检查）',
          defaultValue: false,
        ),
      },
      required: ['name'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(),
        'deleted': JsonBoolean(),
      },
      required: ['name', 'deleted'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Delete Docker Volume',
      destructive: true,
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'mount_volume_prune',
    domain: 'mount',
    title: 'Prune Docker Volumes',
    description:
        '显式清理未使用的 Docker 卷（docker volume prune --force）。默认 all=false 仅清理匿名卷；'
        'all=true 会清理所有未使用的命名卷。若存在未在用但受 retained/builtin 保护的卷，将拒绝批量清理并返回 CONFLICT。'
        '属于破坏性批量操作，将永久丢失卷内数据，调用前须与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'all': JsonBoolean(
          description: '是否同时清理所有未使用的命名卷（默认 false，仅清理匿名卷；极其危险）',
          defaultValue: false,
        ),
        'filters': JsonArray(
          description: '可选 Docker --filter key=value 过滤条件数组',
          items: JsonString(minLength: 1),
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'deletedVolumes': JsonArray(items: JsonString()),
        'reclaimedBytes': JsonInteger(),
        'rawOutput': JsonString(),
      },
      required: ['deletedVolumes', 'rawOutput'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Prune Docker Volumes',
      destructive: true,
      idempotent: false,
    ),
  ),
];

/// MCP `network` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

/// Declarative catalog entries for the `network` domain.
final List<ToolCatalogEntry> networkCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'network_list',
    domain: 'network',
    title: 'List Networks',
    description:
        '列出所有 container 网络（名称、子网、模式、是否内建、当前接入的容器数）。'
        '结果按 id 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'networks': const JsonArray(),
        ...listPageOutputProperties,
      },
      required: ['networks', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Networks'),
  ),
  ToolCatalogEntry(
    name: 'network_get',
    domain: 'network',
    title: 'Get Network',
    description:
        '查看单个网络的详情与接入的容器（id、IP、hostname）。'
        '参数 id 为 network_list 返回的网络 id。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '网络 id（如 default）'),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'plugin': JsonString(),
        'mode': JsonString(),
        'subnet': JsonString(),
        'gateway': JsonString(),
        'builtin': JsonBoolean(),
        'containerCount': JsonInteger(),
        'containers': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'id': JsonString(),
              'hostname': JsonString(),
              'ip': JsonString(),
            },
            required: ['id', 'hostname', 'ip'],
            additionalProperties: false,
          ),
        ),
      },
      required: [
        'id',
        'plugin',
        'mode',
        'builtin',
        'containerCount',
        'containers',
      ],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Get Network'),
  ),
  ToolCatalogEntry(
    name: 'network_create',
    domain: 'network',
    title: 'Create Network',
    description: '创建 Docker 用户自定义网络（docker network create）。禁止使用内建名 bridge/host/none；指定 gateway 时必须同时提供 subnet。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'name': JsonString(
          description: '网络名称（以字母或数字开头，仅含字母、数字、.、_ 或 -）',
          minLength: 1,
        ),
        'driver': JsonString(description: '可选网络驱动（如 bridge）', minLength: 1),
        'subnet': JsonString(
          description: '可选子网 CIDR（如 172.28.0.0/16 或 fd00::/64）',
          minLength: 1,
        ),
        'gateway': JsonString(
          description: '可选网关 IP（须同时提供 subnet）',
          minLength: 1,
        ),
        'internal': JsonBoolean(
          description: '是否禁止网络访问外部（--internal）',
          defaultValue: false,
        ),
        'labels': JsonObject(
          description: '可选网络标签键值对象',
          additionalProperties: JsonString(),
        ),
      },
      required: ['name'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'nativeId': JsonString(),
        'plugin': JsonString(),
        'mode': JsonString(),
        'subnet': JsonString(),
        'gateway': JsonString(),
        'builtin': JsonBoolean(),
        'labels': JsonObject(additionalProperties: JsonString()),
        'containerCount': JsonInteger(),
      },
      required: ['id', 'plugin', 'mode', 'builtin', 'labels', 'containerCount'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Create Network', idempotent: false),
  ),
  ToolCatalogEntry(
    name: 'network_delete',
    domain: 'network',
    title: 'Delete Network',
    description:
        '删除 Docker 用户自定义网络（docker network rm）。始终阻止删除内建网络（bridge/host/none，含按 64 位 nativeId 寻址）。'
        '可选传 expectedNativeId 在删除前核验完整原生 ID 防同名重建。属于破坏性操作，调用前请与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '网络名称或完整 64 位原生 ID', minLength: 1),
        'expectedNativeId': JsonString(
          description: '可选期望的 64 位网络原生 ID，删除前核验身份',
          minLength: 1,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'deleted': JsonBoolean(),
      },
      required: ['id', 'deleted'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Delete Network',
      destructive: true,
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'network_connect',
    domain: 'network',
    title: 'Connect Container to Network',
    description: '将容器接入指定 Docker 网络（docker network connect），可选附加网络内 DNS 别名。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'network': JsonString(description: '目标网络名称或 ID', minLength: 1),
        'container': JsonString(description: '容器名称或 ID', minLength: 1),
        'aliases': JsonArray(
          description: '可选网络内 DNS 别名列表',
          items: JsonString(minLength: 1),
        ),
      },
      required: ['network', 'container'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'network': JsonString(),
        'container': JsonString(),
        'aliases': JsonArray(items: JsonString()),
        'connected': JsonBoolean(),
      },
      required: ['network', 'container', 'aliases', 'connected'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Connect Container to Network',
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'network_disconnect',
    domain: 'network',
    title: 'Disconnect Container from Network',
    description: '将容器从指定 Docker 网络断开（docker network disconnect）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'network': JsonString(description: '网络名称或 ID', minLength: 1),
        'container': JsonString(description: '容器名称或 ID', minLength: 1),
        'force': JsonBoolean(
          description: '是否强制断开（--force）',
          defaultValue: false,
        ),
      },
      required: ['network', 'container'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'network': JsonString(),
        'container': JsonString(),
        'disconnected': JsonBoolean(),
      },
      required: ['network', 'container', 'disconnected'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Disconnect Container from Network',
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'network_prune',
    domain: 'network',
    title: 'Prune Networks',
    description: '显式清理所有未被容器使用的用户自定义网络（docker network prune --force）。属于破坏性批量操作，调用前请与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'filters': JsonArray(
          description: '可选 Docker --filter key=value 过滤条件数组（如 until=24h）',
          items: JsonString(minLength: 1),
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'deletedNetworks': JsonArray(items: JsonString()),
        'rawOutput': JsonString(),
      },
      required: ['deletedNetworks', 'rawOutput'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Prune Networks',
      destructive: true,
      idempotent: false,
    ),
  ),
];

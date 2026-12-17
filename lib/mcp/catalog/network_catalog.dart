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
];

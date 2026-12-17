/// MCP `mount` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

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
];

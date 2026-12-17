/// MCP `registry` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

JsonObject _registryStatusOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'running': const JsonBoolean(),
    'port': const JsonInteger(),
    'containerId': const JsonString(),
    'diskBytes': const JsonInteger(),
  },
  required: ['running', 'port'],
);

/// Declarative catalog entries for the `registry` domain.
final List<ToolCatalogEntry> registryCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'registry_status',
    domain: 'registry',
    title: 'Get Registry Status',
    description: '读取本地 registry 容器、HTTP 健康、端口与数据目录占用。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: _registryStatusOutput(),
    annotations: readOnlyAnnotations('Get Registry Status'),
  ),
  ToolCatalogEntry(
    name: 'registry_start',
    domain: 'registry',
    title: 'Start Local Registry',
    description: '幂等启动 127.0.0.1 上的 registry；首次会拉取并创建容器，保留已有数据。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'port': const JsonInteger(
          description: '宿主机 loopback 端口',
          defaultValue: 5056,
          minimum: 1,
          maximum: 65535,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'running': const JsonBoolean(),
        'port': const JsonInteger(),
        'containerId': const JsonString(),
      },
      required: ['running', 'port', 'containerId'],
    ),
    annotations: catalogAnnotations('Start Local Registry', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'registry_stop',
    domain: 'registry',
    title: 'Stop Local Registry',
    description: '停止 registry 容器，不删除容器或其持久化数据。',
    inputSchema: JsonObject(additionalProperties: false),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{'running': const JsonBoolean()},
      required: ['running'],
    ),
    annotations: catalogAnnotations(
      'Stop Local Registry',
      destructive: true,
      idempotent: true,
    ),
  ),
];

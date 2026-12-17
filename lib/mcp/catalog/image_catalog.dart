/// MCP `image` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

const String _referenceDescription =
    'Docker 镜像引用：name:tag、name@sha256:digest 或镜像 ID；普通名称省略 tag 时默认 :latest。';

const List<String> _auditResultValues = <String>[
  'deleted',
  'retained',
  'failed',
  'tagRemoved',
  'pending',
];

const List<String> _auditSourceValues = <String>[
  'mcp',
  'ui',
  'approvedCleanup',
  'projectReclaim',
  'publishDeleteLocal',
  'publishRollback',
  'service',
  'automaticHistory',
];

const Map<String, JsonSchema> _auditBaseInputProperties = <String, JsonSchema>{
  'since': JsonString(
    format: 'date-time',
    description: '含时区的 RFC 3339 起始时间（含）',
  ),
  'until': JsonString(
    format: 'date-time',
    description: '含时区的 RFC 3339 截止时间（含）',
  ),
  'project': JsonString(),
  'reference': JsonString(),
  'imageId': JsonString(),
  'result': JsonString(enumValues: _auditResultValues),
};

const Map<String, JsonSchema> _auditEntryBaseProperties = <String, JsonSchema>{
  'time': JsonString(),
  'source': JsonString(),
  'project': JsonUnion([JsonString(), JsonNull()]),
  'reference': JsonString(),
  'imageId': JsonUnion([JsonString(), JsonNull()]),
  'reason': JsonString(),
  'result': JsonString(enumValues: _auditResultValues),
};

const List<String> _auditEntryRequired = <String>[
  'time',
  'source',
  'project',
  'reference',
  'imageId',
  'reason',
  'result',
];

/// Declarative catalog entries for the `image` domain.
final List<ToolCatalogEntry> imageCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'image_list',
    domain: 'image',
    title: 'List Images',
    description:
        '列出全部镜像（reference/digest/大小/创建时间）。tag 为 null 且 '
        'dangling=true 的是未被引用的悬空镜像（同名替换构建后的旧镜像）。'
        '结果按 reference 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'images': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'reference': const JsonString(),
              'name': const JsonString(),
              'tag': const JsonString(),
              'digest': const JsonString(),
              'sizeBytes': const JsonInteger(),
              'createdAt': const JsonString(),
              'dangling': const JsonBoolean(),
            },
            required: ['reference', 'dangling'],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['images', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Images'),
  ),
  ToolCatalogEntry(
    name: 'image_inspect',
    domain: 'image',
    title: 'Inspect Image',
    description:
        '通过 docker image inspect 返回镜像的配置摘要（环境变量、入口命令、暴露端口、标签、层数、'
        '支持的平台与完整磁盘大小）以及 raw 原始 JSON 对象。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'reference': const JsonString(description: _referenceDescription),
      },
      required: ['reference'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'image': JsonObject(
          properties: <String, JsonSchema>{
            'reference': const JsonString(),
            'digest': const JsonString(),
            'sizeBytes': const JsonInteger(),
            'layers': const JsonInteger(),
            'platforms': const JsonArray(),
            'config': const JsonObject(),
          },
          required: ['reference'],
        ),
        'raw': const JsonObject(
          description: 'docker image inspect 返回的原始 JSON 对象',
        ),
      },
      required: ['image'],
    ),
    annotations: readOnlyAnnotations('Inspect Image'),
  ),
  ToolCatalogEntry(
    name: 'image_delete',
    domain: 'image',
    title: 'Delete Image',
    description:
        '按 Docker 原生规则移除镜像或 tag。运行时拒绝删除时返回原生错误。'
        '执行前按当前镜像 ID 重查'
        '项目保留记录：任一项目登记 keep 即保护该 ID 的全部 tag、摘要引用与镜像 ID。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'reference': const JsonString(description: _referenceDescription),
      },
      required: ['reference'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'reference': const JsonString(),
        'deleted': const JsonBoolean(),
        'auditStatus': const JsonString(enumValues: ['recorded', 'failed']),
      },
      required: ['reference', 'deleted'],
    ),
    annotations: catalogAnnotations(
      'Delete Image',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'image_delete_audit',
    domain: 'image',
    title: 'Query Image Deletion Audit',
    description:
        '查询最近七天的镜像删除、保留与失败记录，含已删除镜像。按时间倒序分页。'
        '筛选条件同时生效，项目、引用与镜像 ID 精确匹配。自动历史记录的 project 为管理目录路径。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._auditBaseInputProperties,
        ...listPageInputProperties,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'entries': JsonArray(
          items: JsonObject(
            properties: _auditEntryBaseProperties,
            required: _auditEntryRequired,
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['entries', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('Query Image Deletion Audit'),
  ),
  ToolCatalogEntry(
    name: 'image_pull',
    domain: 'image',
    title: 'Pull Image',
    description:
        '拉取镜像到本地。长任务：通过 progress notification 汇报百分比/字节'
        '（桥接侧已折叠到 ~10Hz）；客户端取消会停止本地等待（上游无服务端'
        '取消路由，运行时可能在后台完成拉取）。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'reference': const JsonString(description: _referenceDescription),
        'platform': const JsonString(
          description: '目标平台（如 linux/arm64、linux/amd64），缺省为本机架构',
        ),
      },
      required: ['reference'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'reference': const JsonString(),
        'digest': const JsonString(),
        'sizeBytes': const JsonInteger(),
      },
      required: ['reference'],
    ),
    annotations: catalogAnnotations('Pull Image', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'image_save',
    domain: 'image',
    title: 'Export Image Archive',
    description:
        '用当前 Docker context 导出镜像为 GCM 运行电脑上的 .tar。返回字节数与 SHA-256；不覆盖已有文件。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'reference': JsonString(description: _referenceDescription),
        'path': JsonString(description: 'GCM 所在电脑上的绝对 .tar 路径'),
      },
      required: ['reference', 'path'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'reference': JsonString(),
        'path': JsonString(),
        'context': JsonString(),
        'bytes': JsonInteger(),
        'sha256': JsonString(),
      },
      required: ['reference', 'path', 'context', 'bytes', 'sha256'],
    ),
    annotations: catalogAnnotations('Export Image Archive'),
  ),
  ToolCatalogEntry(
    name: 'image_load',
    domain: 'image',
    title: 'Import Image Archive',
    description: '校验 GCM 所在电脑上的 .tar SHA-256，然后通过当前 Docker context 导入。不启动容器；Docker 可能覆盖归档中同名 tag。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(description: 'GCM 所在电脑上的绝对 .tar 路径'),
        'expectedSha256': JsonString(pattern: r'^[a-f0-9]{64}$'),
        'confirmTagChanges': JsonBoolean(
          description: '确认 Docker 可能恢复或覆盖归档中的同名 tag',
        ),
      },
      required: ['path', 'expectedSha256', 'confirmTagChanges'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(),
        'context': JsonString(),
        'bytes': JsonInteger(),
        'sha256': JsonString(),
        'loadedReferences': JsonArray(items: JsonString()),
      },
      required: ['path', 'context', 'bytes', 'sha256', 'loadedReferences'],
    ),
    annotations: catalogAnnotations('Import Image Archive', destructive: true),
  ),
  ToolCatalogEntry(
    name: 'image_archive_checksum',
    domain: 'image',
    title: 'Compute Image Archive Checksum',
    description:
        '计算 GCM 所在电脑上现有非空普通 .tar 镜像归档的 64 位小写 SHA-256 校验和'
        '（拒绝符号链接），供 image_load 校验使用。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(
          description: 'GCM 所在电脑上的绝对 .tar 路径',
          minLength: 1,
          pattern: r'^/',
        ),
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(),
        'sha256': JsonString(pattern: r'^[a-f0-9]{64}$'),
      },
      required: ['path', 'sha256'],
    ),
    annotations: readOnlyAnnotations('Compute Image Archive Checksum'),
  ),
  ToolCatalogEntry(
    name: 'image_build',
    domain: 'image',
    title: 'Build Image',
    description:
        '独立执行 docker build 构建镜像（不依赖 ghostcontainer.toml；项目受管构建可使用 project_build）。'
        'contextDir 必须为绝对本地目录路径；输出保留尾部（超长时截断并标记 truncated）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'contextDir': JsonString(
          description: '构建上下文的绝对本地目录路径',
          minLength: 1,
          pattern: r'^/',
        ),
        'dockerfile': JsonString(
          description: '可选 Dockerfile 路径（相对上下文目录或绝对路径）',
          minLength: 1,
        ),
        'tag': JsonString(
          description: '可选目标镜像标签（name:tag，不能为摘要或镜像 ID）',
          minLength: 1,
        ),
        'buildArgs': JsonObject(
          description: '可选构建参数键值对象（--build-arg KEY=VALUE）',
          additionalProperties: JsonString(),
        ),
        'target': JsonString(
          description: '可选多阶段构建目标阶段名（--target）',
          minLength: 1,
        ),
        'noCache': JsonBoolean(
          description: '是否禁用构建缓存（--no-cache）',
          defaultValue: false,
        ),
        'platform': JsonString(
          description: '可选目标平台（如 linux/arm64）',
          minLength: 1,
        ),
        'timeoutSeconds': JsonInteger(
          description: '可选构建超时秒数',
          minimum: 1,
          maximum: 7200,
        ),
      },
      required: ['contextDir'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'tag': JsonString(),
        'exitCode': JsonInteger(),
        'output': JsonString(),
        'truncated': JsonBoolean(),
      },
      required: ['exitCode', 'output', 'truncated'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Build Image', idempotent: false),
  ),
  ToolCatalogEntry(
    name: 'image_tag',
    domain: 'image',
    title: 'Tag Image',
    description:
        '为源镜像创建或更新目标标签（docker image tag）。'
        'target 不能为摘要或原始镜像 ID；省略 tag 时默认 :latest。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'source': JsonString(
          description: '源$_referenceDescription',
          minLength: 1,
        ),
        'target': JsonString(
          description: '目标镜像标签（name:tag，不能为摘要或镜像 ID）',
          minLength: 1,
        ),
      },
      required: ['source', 'target'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'source': JsonString(),
        'target': JsonString(),
        'tagged': JsonBoolean(),
      },
      required: ['source', 'target', 'tagged'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Tag Image', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'image_push',
    domain: 'image',
    title: 'Push Image',
    description:
        '将本地镜像推送到远端或本地镜像仓库（docker image push）。输出保留尾部并在超长时标记 truncated。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'reference': JsonString(
          description: _referenceDescription,
          minLength: 1,
        ),
        'timeoutSeconds': JsonInteger(
          description: '可选推送超时秒数',
          minimum: 1,
          maximum: 7200,
        ),
      },
      required: ['reference'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'reference': JsonString(),
        'exitCode': JsonInteger(),
        'output': JsonString(),
        'truncated': JsonBoolean(),
      },
      required: ['reference', 'exitCode', 'output', 'truncated'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Push Image', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'image_history',
    domain: 'image',
    title: 'Image History',
    description: '只读返回镜像各层的构建历史（docker image history），包含层 ID、创建时间、构建指令、大小与标签。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'reference': JsonString(
          description: _referenceDescription,
          minLength: 1,
        ),
      },
      required: ['reference'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'reference': JsonString(),
        'layers': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'id': JsonString(),
              'createdAt': JsonString(),
              'createdSince': JsonString(),
              'createdBy': JsonString(),
              'sizeBytes': JsonInteger(),
              'sizeLabel': JsonString(),
              'comment': JsonString(),
              'tags': JsonArray(items: JsonString()),
            },
            required: ['id', 'createdBy', 'sizeLabel'],
          ),
        ),
      },
      required: ['reference', 'layers'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Image History'),
  ),
  ToolCatalogEntry(
    name: 'image_prune',
    domain: 'image',
    title: 'Prune Images',
    description:
        '显式清理未使用的镜像（docker image prune --force）。默认 all=false 仅清理悬空镜像；'
        '若绑定了项目保留策略且任一候选镜像受 keep 保护，将拒绝批量清理并返回 CONFLICT（error.details.reason="keep"）。'
        '属于破坏性批量操作，调用前请与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'all': JsonBoolean(
          description: '是否清理所有未被容器引用的镜像（默认 false，仅清理悬空镜像）',
          defaultValue: false,
        ),
        'filters': JsonArray(
          description: '可选 Docker --filter key=value 过滤条件数组（如 until=24h）',
          items: JsonString(minLength: 1),
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'untagged': JsonArray(items: JsonString()),
        'deleted': JsonArray(items: JsonString()),
        'reclaimedBytes': JsonInteger(),
        'rawOutput': JsonString(),
      },
      required: ['untagged', 'deleted', 'rawOutput'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Prune Images',
      destructive: true,
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'image_deletion_audit',
    domain: 'image',
    title: 'Query Image Deletion Audit (Extended)',
    description:
        '只读查询镜像删除、保留与失败审计记录（按时间倒序分页）。'
        '在 image_delete_audit 基础上新增 source 来源筛选与 includeEngineId 开关；'
        '原 image_delete_audit 保留用于向后兼容。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._auditBaseInputProperties,
        'source': JsonString(
          description: '按删除审计来源筛选',
          enumValues: _auditSourceValues,
        ),
        'includeEngineId': JsonBoolean(
          description: '是否在每条记录中包含 engineId 字段',
          defaultValue: false,
        ),
        ...listPageInputProperties,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'entries': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              ..._auditEntryBaseProperties,
              'engineId': JsonUnion([JsonString(), JsonNull()]),
            },
            required: _auditEntryRequired,
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['entries', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('Query Image Deletion Audit (Extended)'),
  ),
];

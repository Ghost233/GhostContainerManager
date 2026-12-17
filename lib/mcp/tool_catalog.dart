/// MCP 业务工具声明式注册表（单一事实来源，ADR-0001 / issue #29）。
///
/// 精简注册模式（2026-10-26 用户拍板）：MCP 只对外注册 `gcm_help` 与
/// `gcm_call` 两个工具，业务工具不再逐个出现在 tools/list，改由本
/// 注册表描述、`gcm_call` 按名分发。每个工具的名称、域、title、
/// description、inputSchema、outputSchema、五字段注解与 meta 全部在
/// 条目里声明；gcm_help 渲染、gcm_call 分发前校验（ADR-0002）、各域
/// register 函数与测试全部从这里读取——不存在第二份手工目录。
///
/// handler（业务回调）因依赖 Service 层而留在 lib/mcp/tools/*.dart，
/// 经 [registerCatalogTool] 与条目元数据绑定注册。
library;

import 'package:mcp_dart/mcp_dart.dart';

import '../services/directory_registry.dart';
import '../services/project_cleanup.dart';

import 'tool_registrar.dart';

const String _prefixPattern = r'^[a-z0-9][a-z0-9.-]{0,126}$';
const int containerLogsDefaultTail = 100;

const _directoryPolicyOutput = JsonObject(
  properties: {
    'path': JsonString(),
    'workspaceReleasePreauthorized': JsonBoolean(),
    'workspacePreauthorization': JsonBoolean(),
    'treePreauthorization': JsonBoolean(),
    'longTermRetention': JsonBoolean(),
    'inheritedFrom': JsonString(),
    'imageHistoryGlobalEnabled': JsonBoolean(),
    'imageHistorySupported': JsonBoolean(),
    'imageHistoryDirectoryEnabled': JsonBoolean(),
    'imageHistoryEnabled': JsonBoolean(),
  },
  required: [
    'path',
    'workspaceReleasePreauthorized',
    'treePreauthorization',
    'longTermRetention',
  ],
  additionalProperties: false,
);

/// Shared Compose project options for effective configuration and runtime tools.
const composeProjectInputProperties = <String, JsonSchema>{
  'file': JsonString(description: '单个 Compose 文件的绝对本机路径，与 files 互斥'),
  'files': JsonArray(
    description: '有序 Compose 文件绝对路径，与 file 互斥，后面的文件覆盖前面的文件',
    items: JsonString(),
    minItems: 1,
  ),
  'envFiles': JsonArray(description: '有序环境文件绝对路径', items: JsonString()),
  'profiles': JsonArray(
    description: '要启用的 Compose profiles',
    items: JsonString(),
  ),
  'projectName': JsonString(description: 'Compose 项目名，省略时由 Compose 推断'),
};

const _composeServiceInputProperties = <String, JsonSchema>{
  ...composeProjectInputProperties,
  'path': JsonString(
    description: '已存在的绝对管理目录，须提供 file 或 files 定位 Compose 项目',
    minLength: 1,
  ),
  'service': JsonString(description: 'Compose 原生服务名', minLength: 1),
};

const _composeReplicaIndex = JsonInteger(
  description: 'Compose 原生副本序号（--index）',
  minimum: 1,
);

const _capturedOutputProperties = <String, JsonSchema>{
  'stdout': JsonString(),
  'stderr': JsonString(),
  'truncated': JsonBoolean(),
};

const _composeTaskOutputProperties = <String, JsonSchema>{
  'taskId': JsonString(description: '当前 GCM 实例分配的任务 ID'),
  'state': JsonString(
    description: 'starting、running、paused、restarting、finalizing、unverified、exited 或 failed',
  ),
  'containerId': JsonString(description: '可核实后返回完整 Docker 容器 ID'),
  'exitCode': JsonInteger(),
  ..._capturedOutputProperties,
  'removed': JsonBoolean(),
  'resourceWarning': JsonString(description: '附着进程退出异常、回收或登记未确认时的警告'),
  'error': JsonObject(
    properties: {
      'code': JsonString(),
      'message': JsonString(),
      'hint': JsonString(),
      'source': JsonString(),
    },
  ),
};

const _composeTaskInput = JsonObject(
  properties: <String, JsonSchema>{
    'taskId': JsonString(description: '后台 compose_run 返回的任务 ID', minLength: 1),
  },
  required: ['taskId'],
  additionalProperties: false,
);

const _composeTaskOutput = JsonObject(
  properties: _composeTaskOutputProperties,
  required: ['taskId', 'state'],
  additionalProperties: false,
);

/// 单个业务工具的注册表条目（gcm_help 输出、gcm_call 分发与校验、
/// register*Tools 注册的共同来源）。
class ToolCatalogEntry {
  const ToolCatalogEntry({
    required this.name,
    required this.domain,
    required this.title,
    required this.description,
    required this.inputSchema,
    required this.outputSchema,
    required this.annotations,
    this.meta,
  });

  final String name;
  final String domain;
  final String title;
  final String description;

  /// 业务参数 schema；gcm_call 在调 handler 前用它做分发前校验
  /// （mcp_dart 内建 JsonSchemaValidation，draft 2020-12）。
  final JsonObject inputSchema;

  /// 结构化结果 schema（structuredContent 的对外契约）。
  final JsonObject outputSchema;

  /// 五字段注解（title + readOnly/destructive/idempotent/openWorld
  /// 四个 hint）；规格 §3 约定所有工具 openWorldHint=true。
  final ToolAnnotations annotations;

  /// 透传到 Tool.meta 的扩展元数据；当前所有工具均为 null。
  final Map<String, Object?>? meta;

  /// gcm_help 目录输出形状（精简模式下 schema 不进 tools/list，
  /// 目录条目承载名称/描述/必填参数/注解）。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'domain': domain,
    'title': title,
    'description': description,
    'required': inputSchema.required ?? const <String>[],
    'annotations': <String, Object?>{
      'readOnlyHint': annotations.readOnlyHint,
      'destructiveHint': annotations.destructiveHint,
      'idempotentHint': annotations.idempotentHint,
      'openWorldHint': annotations.openWorldHint,
    },
  };

  /// issue #30：gcm_help tool 模式的完整定义形状（完整 inputSchema /
  /// outputSchema / 五字段注解 / meta 全部序列化为 JSON），同时也是
  /// catalogRevision 哈希的输入形状——两处共用同一序列化，不会漂移。
  Map<String, Object?> toDetailJson() => <String, Object?>{
    'name': name,
    'domain': domain,
    'title': title,
    'description': description,
    'inputSchema': inputSchema.toJson(),
    'outputSchema': outputSchema.toJson(),
    'annotations': <String, Object?>{
      'title': annotations.title,
      'readOnlyHint': annotations.readOnlyHint,
      'destructiveHint': annotations.destructiveHint,
      'idempotentHint': annotations.idempotentHint,
      'openWorldHint': annotations.openWorldHint,
    },
    'meta': meta,
  };
}

/// 把注册表条目的全部声明与 [callback] 绑定注册到 [registrar]。
///
/// 各域 register*Tools 只提供 handler；schema/描述/注解一律取自主注册表。
/// 未知工具名直接抛 [ArgumentError]——注册表与注册代码不允许漂移。
void registerCatalogTool(
  ToolRegistrar registrar,
  String name, {
  required ToolFunction callback,
}) {
  final entry = catalogEntryByName(name);
  if (entry == null) {
    throw ArgumentError.value(name, 'name', '不在工具注册表中的工具名');
  }
  registrar.registerTool(
    entry.name,
    title: entry.title,
    description: entry.description,
    inputSchema: entry.inputSchema,
    outputSchema: entry.outputSchema,
    annotations: entry.annotations,
    meta: entry.meta,
    callback: callback,
  );
}

ToolAnnotations _annotations(
  String title, {
  bool readOnly = false,
  bool destructive = false,
  bool idempotent = false,
}) => ToolAnnotations(
  title: title,
  readOnlyHint: readOnly,
  destructiveHint: destructive,
  idempotentHint: idempotent,
  openWorldHint: true,
);

ToolAnnotations _readOnly(String title) =>
    _annotations(title, readOnly: true, idempotent: true);

/// 项目域定位参数（project 与 path 二选一），与 project_tools 原有声明一致。
JsonObject _selectorInput({
  Map<String, JsonSchema> properties = const <String, JsonSchema>{},
  List<String> required = const <String>[],
}) => JsonObject(
  properties: <String, JsonSchema>{
    'project': const JsonString(
      description: '项目 prefix；与 path 二选一',
      pattern: _prefixPattern,
    ),
    'path': const JsonString(description: '项目目录；与 project 二选一'),
    ...properties,
  },
  required: required,
  additionalProperties: false,
);

JsonObject _composeRunOutput() => const JsonObject(
  properties: <String, JsonSchema>{
    'exitCode': JsonInteger(),
    'output': JsonString(),
    'truncated': JsonBoolean(),
  },
  required: ['exitCode', 'output', 'truncated'],
  additionalProperties: false,
);

JsonObject _projectDetailsOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'project': const JsonString(),
    'path': const JsonString(),
    'images': const JsonArray(items: JsonObject()),
    'containers': const JsonArray(items: JsonObject()),
    'resources': const JsonArray(items: JsonObject()),
  },
  required: ['project', 'images', 'containers'],
);

JsonObject _projectBuildOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'project': const JsonString(),
    'image': const JsonString(),
    'testsPassed': const JsonBoolean(),
    'exitCode': const JsonInteger(),
    'durationMs': const JsonInteger(),
    'output': const JsonString(),
    'failureLogPath': const JsonString(),
    'resourceTracking': const JsonObject(),
  },
  required: ['project', 'image', 'exitCode', 'durationMs'],
);

JsonObject _projectReclaimOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'project': const JsonString(),
    'containers': const JsonObject(),
    'images': const JsonObject(),
    'disk': const JsonObject(),
    'errors': const JsonArray(items: JsonString()),
    'imageCandidates': const JsonObject(),
    'imageDeletionAudit': _imageDeletionAuditReceipts,
  },
  required: ['project', 'containers', 'images', 'disk', 'errors'],
);

JsonObject _projectPublishOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'project': const JsonString(),
    'pushed': const JsonArray(items: JsonObject()),
    'retainedLocal': const JsonArray(items: JsonObject()),
    'imageDeletionAudit': _imageDeletionAuditReceipts,
  },
  required: ['project', 'pushed'],
);

JsonObject _projectRestoreOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'project': const JsonString(),
    'restored': const JsonArray(items: JsonObject()),
  },
  required: ['project', 'restored'],
);

JsonObject _registryStatusOutput() => JsonObject(
  properties: <String, JsonSchema>{
    'running': const JsonBoolean(),
    'port': const JsonInteger(),
    'containerId': const JsonString(),
    'diskBytes': const JsonInteger(),
  },
  required: ['running', 'port'],
);

const String _referenceDescription =
    'Docker 镜像引用：name:tag、name@sha256:digest 或镜像 ID；普通名称省略 tag 时默认 :latest。';

const _imageDeletionAuditReceipts = JsonArray(
  items: JsonObject(
    properties: {
      'reference': JsonString(),
      'status': JsonString(enumValues: ['recorded', 'failed']),
    },
    required: ['reference', 'status'],
  ),
);

/// issue #31：全部列表工具统一的分页入参。limit 默认 50、上限 500；
/// 超出 [1, 500] 由 gcm_call 分发前的 schema 校验拒绝（INVALID_ARGUMENT），
/// 不做静默 clamp。offset 默认 0。
const Map<String, JsonSchema> _listPageInputProperties = <String, JsonSchema>{
  'limit': JsonInteger(
    description: '每页条数：默认 50，上限 500；超出 [1, 500] 报错（INVALID_ARGUMENT）',
    defaultValue: 50,
    minimum: 1,
    maximum: 500,
  ),
  'offset': JsonInteger(
    description: '跳过的条数（从 0 起）；翻页时传上一页响应的 nextOffset',
    defaultValue: 0,
    minimum: 0,
  ),
};

/// issue #31：全部列表工具统一的分页输出信封（列表键之外）。
const Map<String, JsonSchema> _listPageOutputProperties = <String, JsonSchema>{
  'total': JsonInteger(description: '过滤后的总条数'),
  'returned': JsonInteger(description: '本页实际返回的条数'),
  'hasMore': JsonBoolean(description: '是否还有下一页'),
  'nextOffset': JsonUnion([
    JsonInteger(),
    JsonNull(),
  ], description: '下一页的 offset；没有下一页时为 null'),
};

const List<String> _listPageRequired = <String>[
  'total',
  'returned',
  'hasMore',
  'nextOffset',
];

/// 业务工具注册表，域顺序即 gcm_help 目录顺序。
final List<ToolCatalogEntry> kToolCatalog = [
  // ---- system（3）----
  ToolCatalogEntry(
    name: 'system_status',
    domain: 'system',
    title: 'Runtime Status',
    description: '返回 Docker 端点连接状态、CLI 与 Engine 版本和资源计数；不按引擎品牌或固定大版本设门槛。',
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
      },
      required: ['level', 'ready', 'versionSupported'],
    ),
    annotations: _readOnly('Runtime Status'),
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
    annotations: _annotations('Start Runtime', idempotent: true),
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
    annotations: _annotations(
      'Stop Runtime',
      destructive: true,
      idempotent: true,
    ),
  ),
  // ---- container ----
  ToolCatalogEntry(
    name: 'container_list',
    domain: 'container',
    title: 'List Containers',
    description:
        '列出 Docker 容器（id/镜像/状态/标签/网络）。'
        'label 参数为精确 key=value 过滤（如 com.ghost233.compose.project=web）；'
        'all=false 时只返回运行中的容器。'
        '结果按 id 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'all': const JsonBoolean(description: '是否包含已停止的容器', defaultValue: true),
        'label': const JsonString(description: '精确标签过滤，格式 key=value'),
        'status': const JsonString(
          description: '按生命周期状态过滤',
          enumValues: ['unknown', 'stopped', 'running', 'stopping'],
        ),
        ..._listPageInputProperties,
      },
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'containers': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'id': const JsonString(),
              'name': const JsonString(),
              'image': const JsonString(),
              'status': const JsonString(),
              'labels': const JsonObject(),
              'createdAt': const JsonString(),
              'networks': const JsonArray(),
            },
            required: ['id', 'name', 'image', 'status'],
          ),
        ),
        ..._listPageOutputProperties,
      },
      required: ['containers', ..._listPageRequired],
    ),
    annotations: _readOnly('List Containers'),
  ),
  ToolCatalogEntry(
    name: 'container_inspect',
    domain: 'container',
    title: 'Inspect Container',
    description:
        '返回单个容器的完整详情：状态、镜像、标签、网络、入口命令、环境变量、'
        '端口映射、停止信号与原始 configuration。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{'container': const JsonObject()},
      required: ['container'],
    ),
    annotations: _readOnly('Inspect Container'),
  ),
  ToolCatalogEntry(
    name: 'container_logs',
    domain: 'container',
    title: 'Read Container Logs',
    description:
        '一次性读取容器日志，保留 Docker 的原始时间戳。'
        '可将已读时间戳作为 since 续读；边界匹配遵循 Docker 语义。'
        'stdout/stderr 各最多 64 KiB，超限时返回截断标记。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '容器列表返回的 id，或已有的容器名称或 ID'),
        'tail': JsonInteger(
          description: '至多读取最近的行数',
          minimum: 0,
          defaultValue: containerLogsDefaultTail,
        ),
        'since': JsonString(
          description: 'Docker --since 使用的时间戳、Unix 时间或相对时长',
          minLength: 1,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'stdout': JsonString(),
        'stderr': JsonString(),
        'truncated': JsonBoolean(),
      },
      required: ['id', 'stdout', 'stderr', 'truncated'],
      additionalProperties: false,
    ),
    annotations: _readOnly('Read Container Logs'),
  ),
  ToolCatalogEntry(
    name: 'container_stats',
    domain: 'container',
    title: 'Container Stats',
    description:
        '返回单个运行中容器的一次性资源快照（内存/CPU 百分比/网络/块设备/进程数）。'
        '需要速率时请自行轮询本工具（建议 2 秒间隔）。容器未运行时返回 CONFLICT 错误。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'stats': JsonObject(
          properties: <String, JsonSchema>{
            'id': const JsonString(),
            'memoryUsageBytes': const JsonInteger(),
            'memoryLimitBytes': const JsonInteger(),
            'memoryUtilization': const JsonNumber(),
            'cpuUsageUsec': const JsonInteger(),
            'cpuPercent': const JsonNumber(),
            'networkRxBytes': const JsonInteger(),
            'networkTxBytes': const JsonInteger(),
            'blockReadBytes': const JsonInteger(),
            'blockWriteBytes': const JsonInteger(),
            'numProcesses': const JsonInteger(),
          },
          required: ['id'],
        ),
      },
      required: ['stats'],
    ),
    annotations: _readOnly('Container Stats'),
  ),
  ToolCatalogEntry(
    name: 'container_create',
    domain: 'container',
    title: 'Create Container',
    description:
        '从本地镜像创建容器，默认只创建不启动。镜像不存在时不会自动拉取；'
        'name 重名会返回 CONFLICT。env 是键值对象，ports 是 host/container 端口对象数组。'
        'mounts 定义主机目录挂载，labels 是字符串标签对象。'
        '项目工程容器应先维护 Compose 及环境配置，传入参数须与配置一致；可优先使用 compose_up。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'name': const JsonString(description: '容器名称；省略时生成名称'),
        'image': const JsonString(description: '本地镜像引用，必填'),
        'command': const JsonArray(
          description: '覆盖镜像入口命令的参数数组',
          items: JsonString(),
        ),
        'env': const JsonObject(
          description: '环境变量键值对象，值会转换为 KEY=VALUE',
          additionalProperties: JsonString(),
        ),
        'ports': const JsonArray(
          description: '端口映射；proto 缺省为 tcp',
          items: JsonObject(
            properties: <String, JsonSchema>{
              'host': JsonInteger(minimum: 1, maximum: 65535),
              'container': JsonInteger(minimum: 1, maximum: 65535),
              'proto': JsonString(enumValues: ['tcp', 'udp']),
            },
            required: ['host', 'container'],
            additionalProperties: false,
          ),
        ),
        'network': const JsonString(description: '目标网络名称'),
        'mounts': const JsonArray(
          description: '主机目录挂载；target 必须是容器内绝对路径',
          items: JsonObject(
            properties: <String, JsonSchema>{
              'source': JsonString(description: '主机目录绝对路径'),
              'target': JsonString(description: '容器内挂载点绝对路径'),
              'readonly': JsonBoolean(
                description: '是否只读挂载',
                defaultValue: false,
              ),
            },
            required: ['source', 'target'],
            additionalProperties: false,
          ),
        ),
        'labels': const JsonObject(
          description: '容器标签；键和值均为字符串',
          additionalProperties: JsonString(),
        ),
        'start': const JsonBoolean(description: '创建后立即启动', defaultValue: false),
      },
      required: ['image'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(),
        'name': const JsonString(),
        'status': const JsonString(),
        'warnings': const JsonArray(items: JsonString()),
      },
      required: ['id', 'name', 'status', 'warnings'],
    ),
    annotations: _annotations('Create Container'),
  ),
  ToolCatalogEntry(
    name: 'container_start',
    domain: 'container',
    title: 'Start Container',
    description: '启动容器；已经处于 running 时幂等成功。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(),
        'status': const JsonString(),
      },
      required: ['id', 'status'],
    ),
    annotations: _annotations('Start Container', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'container_stop',
    domain: 'container',
    title: 'Stop Container',
    description:
        '优雅停止容器；默认等待 5 秒，超时由 runtime 发送 SIGKILL。'
        'stoppedGracefully 按已停止状态或停止调用是否短于 timeout 保守推导，'
        'runtime 不直接报告实际是否发生 SIGKILL 升级。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'timeoutSeconds': const JsonInteger(
          description: '优雅停止等待秒数，0 表示立即升级',
          defaultValue: 5,
          minimum: 0,
          maximum: 2147483647,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(),
        'status': const JsonString(),
        'stoppedGracefully': const JsonBoolean(),
      },
      required: ['id', 'status', 'stoppedGracefully'],
    ),
    annotations: _annotations('Stop Container', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'container_restart',
    domain: 'container',
    title: 'Restart Container',
    description: '按 stop 后 start 合成重启，非原子操作；停止超时时由 runtime 发送 SIGKILL。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'timeoutSeconds': const JsonInteger(
          description: '停止阶段的优雅等待秒数',
          defaultValue: 5,
          minimum: 0,
          maximum: 2147483647,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(),
        'status': const JsonString(),
      },
      required: ['id', 'status'],
    ),
    // issue #32：restart 标非幂等。MCP idempotentHint 的语义是「重复调用
    // 无额外效果」，而 restart 每次执行都是一个完整的 stop+start 周期
    // （合成、非原子），重复调用有额外效果（多一个重启周期）。失败后
    // 安全重试 ≠ 幂等。文档侧漂移（mcp-tools.md §3.1 标 I=✓、§5 幂等集
    // 含 restart、container-lifecycle.md §2 矩阵写「可安全重试」）已在
    // #32 交付回报记录，由 Lead 统一改文档。
    annotations: _annotations('Restart Container', idempotent: false),
  ),
  ToolCatalogEntry(
    name: 'container_kill',
    domain: 'container',
    title: 'Kill Container',
    description: '向容器主进程发送信号；signal 默认 KILL，也可为 TERM、INT、HUP 等。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'signal': const JsonString(
          description: 'Unix 信号名称',
          defaultValue: 'KILL',
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(),
        'signal': const JsonString(),
        'status': const JsonString(),
      },
      required: ['id', 'signal', 'status'],
    ),
    annotations: _annotations(
      'Kill Container',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'container_delete',
    domain: 'container',
    title: 'Delete Container',
    description:
        '删除容器。running 容器必须显式 force=true；stopping 容器即使 force 也会返回 CONFLICT，'
        '必须等待停止完成。重复删除不存在的容器按幂等成功处理。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'force': const JsonBoolean(
          description: '允许强制删除 running 容器，不绕过 stopping',
          defaultValue: false,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(),
        'deleted': const JsonBoolean(),
      },
      required: ['id', 'deleted'],
    ),
    annotations: _annotations(
      'Delete Container',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'container_exec',
    domain: 'container',
    title: 'Execute Container Command',
    description:
        '在运行中的容器内执行一次性非 TTY 命令。command 为 argv 数组，不经过 shell；'
        '分别返回 stdout/stderr（各最多 64 KiB）、退出码与截断标记。'
        '非零退出码是命令结果而非工具错误。timeoutSeconds 默认 60，最大 600。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '运行中容器 id'),
        'command': const JsonArray(
          description: '可执行文件及参数的 argv 数组',
          items: JsonString(),
        ),
        'timeoutSeconds': const JsonInteger(
          description: '等待命令退出的秒数',
          defaultValue: 60,
          minimum: 1,
          maximum: 600,
        ),
        'workdir': const JsonString(description: '容器内工作目录'),
        'env': const JsonObject(
          description: '覆盖容器环境变量的键值对象',
          additionalProperties: JsonString(),
        ),
      },
      required: ['id', 'command'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'exitCode': const JsonInteger(),
        'stdout': const JsonString(),
        'stderr': const JsonString(),
        'truncated': const JsonBoolean(),
      },
      required: ['exitCode', 'stdout', 'stderr', 'truncated'],
      additionalProperties: false,
    ),
    annotations: _annotations('Execute Container Command'),
  ),
  // ---- image ----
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
      properties: _listPageInputProperties,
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
        ..._listPageOutputProperties,
      },
      required: ['images', ..._listPageRequired],
    ),
    annotations: _readOnly('List Images'),
  ),
  ToolCatalogEntry(
    name: 'image_inspect',
    domain: 'image',
    title: 'Inspect Image',
    description:
        '返回镜像的配置摘要：环境变量、入口命令、暴露端口、标签、层数、'
        '支持的平台与完整磁盘大小（非 descriptor 大小）。',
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
      },
      required: ['image'],
    ),
    annotations: _readOnly('Inspect Image'),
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
    annotations: _annotations(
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
        'result': JsonString(
          enumValues: [
            'deleted',
            'retained',
            'failed',
            'tagRemoved',
            'pending',
          ],
        ),
        ..._listPageInputProperties,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'entries': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'time': JsonString(),
              'source': JsonString(),
              'project': JsonUnion([JsonString(), JsonNull()]),
              'reference': JsonString(),
              'imageId': JsonUnion([JsonString(), JsonNull()]),
              'reason': JsonString(),
              'result': JsonString(
                enumValues: [
                  'deleted',
                  'retained',
                  'failed',
                  'tagRemoved',
                  'pending',
                ],
              ),
            },
            required: [
              'time',
              'source',
              'project',
              'reference',
              'imageId',
              'reason',
              'result',
            ],
          ),
        ),
        ..._listPageOutputProperties,
      },
      required: ['entries', ..._listPageRequired],
    ),
    annotations: _readOnly('Query Image Deletion Audit'),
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
    annotations: _annotations('Pull Image', idempotent: true),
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
    annotations: _annotations('Export Image Archive'),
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
    annotations: _annotations('Import Image Archive', destructive: true),
  ),
  // ---- mount（2）----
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
      properties: _listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'mounts': const JsonArray(),
        ..._listPageOutputProperties,
      },
      required: ['mounts', ..._listPageRequired],
    ),
    annotations: _readOnly('List Mounts'),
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
    annotations: _readOnly('Inspect Mount'),
  ),
  // ---- network（2）----
  ToolCatalogEntry(
    name: 'network_list',
    domain: 'network',
    title: 'List Networks',
    description:
        '列出所有 container 网络（名称、子网、模式、是否内建、当前接入的容器数）。'
        '结果按 id 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: _listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'networks': const JsonArray(),
        ..._listPageOutputProperties,
      },
      required: ['networks', ..._listPageRequired],
    ),
    annotations: _readOnly('List Networks'),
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
    annotations: _readOnly('Get Network'),
  ),
  // ---- compose ----
  ToolCatalogEntry(
    name: 'compose_list',
    domain: 'compose',
    title: 'List Compose Projects',
    description:
        '按容器 label（com.docker.compose.project / com.docker.compose.service）聚合当前存在的 '
        'Compose 项目：项目名、服务清单、各服务对应容器与状态。'
        '支持按管理目录登记、项目名和服务名筛选，返回 Docker 健康状态。'
        '结果按 name 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._listPageInputProperties,
        'path': JsonString(description: '按已登记的绝对管理目录筛选容器'),
        'projectName': JsonString(description: '按 Compose 原生项目名筛选'),
        'service': JsonString(description: '按 Compose 原生服务名筛选'),
      },
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'projects': const JsonArray(),
        ..._listPageOutputProperties,
      },
      required: ['projects', ..._listPageRequired],
    ),
    annotations: _readOnly('List Compose Projects'),
  ),
  ToolCatalogEntry(
    name: 'compose_events',
    domain: 'compose',
    title: 'Read Docker Container Events',
    description:
        '读取 Docker 当前保留的 create、start、die、oom 容器事件。'
        '可按 Compose 项目名、服务名、完整容器 ID 或管理目录归属筛选。'
        '容器回收后仍可查询引擎尚保留的事件。按 Docker 返回顺序分页。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._listPageInputProperties,
        'path': JsonString(description: '按已登记的绝对管理目录筛选（支持符号链接别名）'),
        'projectName': JsonString(description: 'Compose 原生项目名'),
        'service': JsonString(description: 'Compose 原生服务名'),
        'containerId': JsonString(
          description: '完整 Docker 容器 ID（无需容器仍在）',
          pattern: r'^[a-f0-9]{64}$',
        ),
        'since': JsonString(
          description: 'Docker 支持的起始时间戳、Unix 时间或相对时长，省略则读取所有保留事件',
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'events': const JsonArray(
          items: JsonObject(
            properties: {
              'action': JsonString(
                enumValues: ['create', 'start', 'die', 'oom'],
              ),
              'containerId': JsonString(),
              'time': JsonInteger(description: 'Docker Unix 时间（秒）'),
              'timeNano': JsonString(description: 'Docker Unix 时间（纳秒，十进制字符串）'),
              'name': JsonString(),
              'image': JsonString(),
              'projectName': JsonString(),
              'service': JsonString(),
              'exitCode': JsonInteger(),
              'execDuration': JsonString(),
            },
            required: ['action', 'containerId', 'time', 'timeNano'],
          ),
        ),
        ..._listPageOutputProperties,
      },
      required: ['events', ..._listPageRequired],
    ),
    annotations: _readOnly('Read Docker Container Events'),
  ),
  ToolCatalogEntry(
    name: 'compose_config',
    domain: 'compose',
    title: 'Validate Compose Configuration',
    description:
        '只读校验本地 Compose 配置。默认 static 模式仅接收 file，可用 summary 返回隔离摘要。'
        'effective 模式接收 file 或有序 files，可指定 envFiles、profiles 和 projectName。'
        '使用原生 Compose 合并与插值，返回原始生效字段（可能包含来自环境的真实值）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ...composeProjectInputProperties,
        'mode': JsonString(
          description: '静态校验或原生生效配置渲染',
          enumValues: ['static', 'effective'],
          defaultValue: 'static',
        ),
        'summary': JsonBoolean(
          description: '仅静态模式：返回有界的服务隔离摘要',
          defaultValue: false,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'valid': JsonBoolean(),
        'services': JsonArray(items: JsonObject()),
        'config': JsonObject(description: 'effective 模式返回的原生 Compose JSON 配置'),
      },
      required: ['valid'],
    ),
    annotations: _readOnly('Validate Compose Configuration'),
  ),
  ToolCatalogEntry(
    name: 'compose_up',
    domain: 'compose',
    title: 'Compose Up',
    description:
        '运行标准 docker compose up --detach（未安装 Docker Compose 时返回'
        ' NOT_FOUND 与安装指引）。接受与 compose_config 生效模式相同的项目选项。'
        '指定 path 时核对管理目录与实际 Compose 项目，登记新建的容器。'
        '输出为插件的人类可读文本'
        '原样透传（超长时保留尾部并标记 truncated）。'
        '可用 dryRun 只打印计划不改动任何资源。protectRollout 仅用于已配置本机流量探针的单服务受管换版，返回旧镜像回收结果。'
        '项目工程容器以项目内维护的 Compose 及环境配置固定运行参数。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ...composeProjectInputProperties,
        'path': JsonString(description: '绝对管理目录，省略时保留原有启动行为'),
        'services': JsonArray(
          description: '要启动的 Compose 服务，省略时使用原生默认选择',
          items: JsonString(),
          minItems: 1,
        ),
        'noDeps': JsonBoolean(description: '不启动依赖服务（--no-deps）'),
        'wait': JsonBoolean(description: '等待服务运行或健康（--wait）'),
        'build': JsonBoolean(description: '启动前构建镜像（--build）'),
        'noBuild': JsonBoolean(description: '禁止构建镜像（--no-build）'),
        'dryRun': JsonBoolean(
          description: '只计算并打印计划，不创建/修改资源',
          defaultValue: false,
        ),
        'forceRecreate': JsonBoolean(
          description: '强制重建 Compose 选中的容器（--force-recreate）',
          defaultValue: false,
        ),
        'protectRollout': JsonBoolean(
          description: '核对旧实例、回退点和实际路由后执行单服务换版，需要 path 和单项 services。',
          defaultValue: false,
        ),
        'pull': JsonString(
          description:
              '显式覆盖镜像拉取策略。省略时，有 path 使用 Compose 原生策略，无 path 沿用 missing',
          enumValues: ['missing', 'always', 'never'],
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'exitCode': JsonInteger(),
        'output': JsonString(),
        'truncated': JsonBoolean(),
        'imageHistory': JsonArray(items: JsonObject()),
      },
      required: ['exitCode', 'output', 'truncated'],
      additionalProperties: false,
    ),
    annotations: _annotations('Compose Up', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'compose_run',
    domain: 'compose',
    title: 'Run One-off Compose Task',
    description:
        '从管理目录选定服务运行一次性任务，沿用服务网络、挂载与环境。'
        '以非 TTY 运行，返回完整 Docker 容器 ID、经运行时核验的退出码及两路输出（各最多 64 KiB）。'
        '非零退出作为执行结果返回。默认核验退出后回收任务容器；需要保留容器内产物时请用 rm=false，按管理目录登记。'
        'background=true 时立即返回任务 ID 和 starting 状态，可在同一 GCM 实例查询、等待或取消。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._composeServiceInputProperties,
        'command': JsonArray(description: '覆盖服务命令的 argv', items: JsonString()),
        'entrypoint': JsonString(description: '原生 Compose --entrypoint 字符串'),
        'stdin': JsonString(description: '一次性写入 UTF-8 标准输入，随后关闭输入'),
        'volumes': JsonArray(
          description: '逐项传递原生 --volume 挂载映射',
          items: JsonString(),
        ),
        'noDeps': JsonBoolean(
          description: '不启动依赖服务（--no-deps）',
          defaultValue: false,
        ),
        'background': JsonBoolean(description: '显式提交后台任务', defaultValue: false),
        'rm': JsonBoolean(description: '获取退出结果后回收任务容器', defaultValue: true),
      },
      required: ['path', 'service'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: _composeTaskOutputProperties,
      additionalProperties: false,
      extra: {
        'oneOf': [
          {
            'required': [
              'containerId',
              'exitCode',
              'stdout',
              'stderr',
              'truncated',
              'removed',
            ],
          },
          {
            'required': ['taskId', 'state'],
          },
        ],
      },
    ),
    annotations: _annotations('Run One-off Compose Task'),
  ),
  ToolCatalogEntry(
    name: 'compose_task_status',
    domain: 'compose',
    title: 'Read Compose Task Status',
    description: '查询本实例提交的后台任务，容器身份可核实后返回完整 ID；终态包含退出码及两路输出。',
    inputSchema: _composeTaskInput,
    outputSchema: _composeTaskOutput,
    annotations: _readOnly('Read Compose Task Status'),
  ),
  ToolCatalogEntry(
    name: 'compose_task_wait',
    domain: 'compose',
    title: 'Wait for Compose Task',
    description:
        '等待 Docker 核实任务退出并保存两路输出，返回实际退出码和回收结果。'
        'Docker wait 与 inspect 一致、附着进程退出码不同的任务会保留容器，以便取证。',
    inputSchema: _composeTaskInput,
    outputSchema: _composeTaskOutput,
    annotations: _readOnly('Wait for Compose Task'),
  ),
  ToolCatalogEntry(
    name: 'compose_task_cancel',
    domain: 'compose',
    title: 'Cancel Compose Task',
    description:
        '等待任务容器身份可核实，仅对该容器的完整 ID 执行 Docker stop，返回核实的退出结果；已经退出的任务返回原结果。',
    inputSchema: _composeTaskInput,
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._composeTaskOutputProperties,
        'stopStatus': JsonString(
          description:
              'alreadyExited、stopConfirmed 或 exitConfirmed（stop 未确认但已观测到退出）',
        ),
      },
      required: ['taskId', 'state', 'stopStatus'],
      additionalProperties: false,
    ),
    annotations: _annotations('Cancel Compose Task', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'compose_exec',
    domain: 'compose',
    title: 'Execute in Compose Service',
    description:
        '在指定管理目录的 Compose 服务中非交互执行命令，使用原生默认副本或显式 index。'
        '返回真实退出码及分开的 stdout/stderr（各最多 64 KiB）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._composeServiceInputProperties,
        'index': _composeReplicaIndex,
        'command': JsonArray(
          description: '命令和参数按原顺序传递',
          items: JsonString(),
          minItems: 1,
        ),
      },
      required: ['path', 'service', 'command'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'exitCode': JsonInteger(),
        ..._capturedOutputProperties,
      },
      required: ['exitCode', 'stdout', 'stderr', 'truncated'],
      additionalProperties: false,
    ),
    annotations: _annotations('Execute in Compose Service'),
  ),
  ToolCatalogEntry(
    name: 'compose_logs',
    domain: 'compose',
    title: 'Read Compose Service Logs',
    description:
        '一次性读取指定管理目录的 Compose 服务日志，保留原生容器前缀和时间戳。'
        '省略 index 时按 Compose 聚合；可用 since 传回原始时间戳续读。'
        'stdout/stderr 各最多 64 KiB。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ..._composeServiceInputProperties,
        'index': _composeReplicaIndex,
        'tail': JsonInteger(
          description: '每个容器至多读取最近的行数',
          minimum: 0,
          defaultValue: containerLogsDefaultTail,
        ),
        'since': JsonString(
          description: 'Compose --since 使用的时间戳或相对时长',
          minLength: 1,
        ),
      },
      required: ['path', 'service'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: _capturedOutputProperties,
      required: ['stdout', 'stderr', 'truncated'],
      additionalProperties: false,
    ),
    annotations: _readOnly('Read Compose Service Logs'),
  ),
  ToolCatalogEntry(
    name: 'compose_stop',
    domain: 'compose',
    title: 'Stop Compose Service',
    description: '按原生 docker compose stop 停止指定管理目录中服务的容器，保留容器及其他服务状态。',
    inputSchema: const JsonObject(
      properties: _composeServiceInputProperties,
      required: ['path', 'service'],
      additionalProperties: false,
    ),
    outputSchema: _composeRunOutput(),
    annotations: _annotations('Stop Compose Service', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'compose_down',
    domain: 'compose',
    title: 'Compose Down',
    description:
        '运行 container compose down，停止并移除项目的容器与其创建的网络'
        '（removeOrphans 可同时删除孤立容器）。file 与 projectName 至少提供一项；'
        '输出为人类可读文本原样透传。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'file': JsonString(description: 'compose 文件绝对路径（与 projectName 至少一项）'),
        'projectName': JsonString(description: '项目名（与 file 至少一项）'),
        'removeOrphans': JsonBoolean(
          description: '删除项目中未声明的孤立容器',
          defaultValue: false,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: _composeRunOutput(),
    annotations: _annotations(
      'Compose Down',
      destructive: true,
      idempotent: true,
    ),
  ),
  // ---- project（11）----
  ToolCatalogEntry(
    name: 'project_list',
    domain: 'project',
    title: 'List Projects',
    description:
        '列出容器 label 与 ghostcontainer.toml 发现的项目。'
        '结果按 project 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: _listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'projects': const JsonArray(items: JsonObject()),
        ..._listPageOutputProperties,
      },
      required: ['projects', ..._listPageRequired],
    ),
    annotations: _readOnly('List Projects'),
  ),
  ToolCatalogEntry(
    name: 'project_get',
    domain: 'project',
    title: 'Get Project',
    description: '返回项目镜像、容器与使用状态，以及持久化资源关系 resources；project 与 path 二选一。',
    inputSchema: _selectorInput(),
    outputSchema: _projectDetailsOutput(),
    annotations: _readOnly('Get Project'),
  ),
  ToolCatalogEntry(
    name: 'project_init',
    domain: 'project',
    title: 'Init Project',
    description: '在项目目录创建仅含 prefix 的 ghostcontainer.toml。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'path': const JsonString(description: '项目目录'),
        'prefix': const JsonString(
          description: '项目前缀；默认使用目录名',
          pattern: _prefixPattern,
        ),
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'path': const JsonString(),
        'prefix': const JsonString(),
      },
      required: ['path', 'prefix'],
    ),
    annotations: _annotations('Init Project'),
  ),
  ToolCatalogEntry(
    name: 'project_build',
    domain: 'project',
    title: 'Build Project Image',
    description:
        '构建 {prefix}-{name}:latest。MCP 默认跳过测试；'
        '显式测试使用 project_test 的 command。成功登记镜像身份并返回 resourceTracking（资源记录及待批准清理计划）；关系获取失败仅返回 warning。失败返回末50行与持久日志路径。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'name': const JsonString(
          description: '镜像自定义名，不含项目前缀或 tag',
          pattern: _prefixPattern,
        ),
        'dockerfile': const JsonString(),
        'context': const JsonString(),
        'buildArgs': const JsonObject(additionalProperties: JsonString()),
        'skipTests': const JsonBoolean(defaultValue: true),
        'noCache': const JsonBoolean(defaultValue: false),
      },
      required: ['name'],
    ),
    outputSchema: _projectBuildOutput(),
    annotations: _annotations('Build Project Image'),
  ),
  ToolCatalogEntry(
    name: 'project_test',
    domain: 'project',
    title: 'Test Project Image',
    description: '用必传 command 运行一次性测试容器；非零退出是结果数据。项目测试的运行配置应在 Compose 及环境配置中固定，调用方核对参数一致后使用本工具。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'name': const JsonString(pattern: _prefixPattern),
        'command': const JsonArray(
          description: '测试命令及参数，必须是非空字符串数组',
          items: JsonString(),
        ),
      },
      required: ['name', 'command'],
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'project': const JsonString(),
        'image': const JsonString(),
        'exitCode': const JsonInteger(),
        'stdout': const JsonString(),
        'stderr': const JsonString(),
        'truncated': const JsonBoolean(),
        'durationMs': const JsonInteger(),
      },
      required: [
        'project',
        'image',
        'exitCode',
        'stdout',
        'stderr',
        'truncated',
        'durationMs',
      ],
    ),
    annotations: _annotations('Test Project Image'),
  ),
  ToolCatalogEntry(
    name: 'project_reclaim',
    domain: 'project',
    title: 'Reclaim Project',
    description:
        '停删项目容器并仅释放无引用项目镜像；dryRun 返回同构预演与 imageCandidates。'
        '执行前按预览确认的引用和镜像 ID 重查项目归属、容器引用与跨项目保留；'
        '变化或受保护项列入 retained，不发起删除。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'dryRun': const JsonBoolean(defaultValue: false),
        'force': const JsonBoolean(defaultValue: true),
        'approvedImages': const JsonObject(
          description: 'dryRun 返回的 imageCandidates，用于执行前核对引用和镜像 ID',
        ),
      },
    ),
    outputSchema: _projectReclaimOutput(),
    annotations: _annotations(
      'Reclaim Project',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'project_publish',
    domain: 'project',
    title: 'Publish Project Image',
    description:
        'tag 并 plain-HTTP 推送到 127.0.0.1:5056，可选删除两个本地 tag。'
        '删除同样受项目保留保护：被保留的 tag 留在本地并在 retainedLocal 报告原因；'
        '推送失败只回滚本次新建的 registry tag。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'name': const JsonString(pattern: _prefixPattern),
        'deleteLocal': const JsonBoolean(defaultValue: false),
        'expectedImageId': const JsonString(
          description: '已选择的完整镜像 ID；与当前内容不符时拒绝删除本地 tag',
        ),
      },
      required: ['name'],
    ),
    outputSchema: _projectPublishOutput(),
    annotations: _annotations('Publish Project Image', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'project_restore',
    domain: 'project',
    title: 'Restore Project Image',
    description: '从本地 plain-HTTP registry 拉回并 tag 回项目镜像名。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'name': const JsonString(pattern: _prefixPattern),
      },
      required: ['name'],
    ),
    outputSchema: _projectRestoreOutput(),
    annotations: _annotations('Restore Project Image', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'project_resource_record',
    domain: 'project',
    title: 'Record Project Resource',
    description:
        '登记或更新资源用途、任务、依赖与替代关系；显式登记可接管无标签资源。'
        '依赖使用资源 ID，替代对象仅限本项目同类资源。完整更新元数据，缺省标志为 false，'
        '但省略 keep 沿用原保留状态；解除保留使用 project_resource_release_keep。'
        '资源清单由 project_get.resources 读取。使用 path 与留存 Compose 容器的完整 ID 更新产物收集状态；'
        'resultsCollected=true 表示调用方已收集产物，同目录留存容器的依赖使用完整 ID。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'kind': const JsonString(enumValues: ['image', 'container']),
        'reference': const JsonString(description: '镜像完整 name:tag 或容器 ID'),
        'purpose': const JsonString(
          description: '资源用途，如 toolchain/dependency/test/service',
        ),
        'taskId': const JsonString(),
        'dependsOn': const JsonArray(items: JsonString()),
        'supersedes': const JsonArray(items: JsonString()),
        'temporary': const JsonBoolean(defaultValue: false),
        'resultsCollected': const JsonBoolean(defaultValue: false),
        'keep': const JsonBoolean(
          description: '保留该镜像内容；省略时沿用原值，显式 false 解除本条记录的保留',
        ),
      },
      required: ['kind', 'reference', 'purpose'],
    ),
    outputSchema: const JsonObject(),
    annotations: _annotations('Record Project Resource', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_policy',
    domain: 'project',
    title: 'Read Directory Cleanup Policy',
    description:
        '读取指定管理目录当前的 A 级历史回收、工作区收尾预授权与长期保留状态。'
        '长期保留时跳过释放提醒，仍可主动暂停。预授权仍须逐目录复核独占、使用结束及安全条件。'
        '历史回收和持久数据删除分别适用各自授权。',
    inputSchema: const JsonObject(
      properties: {
        'path': JsonString(pattern: r'^/', description: '存在的绝对管理目录'),
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: _directoryPolicyOutput,
    annotations: _annotations(
      'Read Directory Cleanup Policy',
      readOnly: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_policy_tighten',
    domain: 'project',
    title: 'Restrict Directory Cleanup Policy',
    description:
        '对已登记的当前目录关闭 A 级自动回收、关闭 B 级预授权，或开启长期保留。每次只更新所选项。'
        '开启自动回收、授予预授权、修改树策略或解除长期保留须在桌面完成。',
    inputSchema: JsonObject(
      properties: {
        'path': const JsonString(
          pattern: r'^/',
          description: '已登记且能核实身份的绝对管理目录',
        ),
        'action': JsonString(
          enumValues: DirectoryPolicyRestriction.values
              .map((action) => action.name)
              .toList(),
        ),
      },
      required: const ['path', 'action'],
      additionalProperties: false,
    ),
    outputSchema: _directoryPolicyOutput,
    annotations: _annotations(
      'Restrict Directory Cleanup Policy',
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_plan',
    domain: 'project',
    title: 'Plan Project Cleanup',
    description:
        '传绝对管理目录 path 和 mode（history/workspace/deep）读取只读回收预览。'
        '开工先检查以复用已有环境，结束后在移除工作树前检查，并分别报告业务测试与资源收尾结果。'
        '显式模式默认只读；mode=workspace 且 prepareApproval=true 时签发审批计划。'
        '工作区计划按原生身份逐项列出符合条件的 Docker 与 Kubernetes 对象，并保留数据卷和命名空间。'
        '工作区已释放后，仅由用户主动以 mode=deep 和 prepareApproval=true 申请独立计划，逐卷二次确认。'
        'workspaceAction 可选择暂停或按本次 GCM 运行中确认成功暂停的对象恢复。须逐项批准，重启后重新按当前配置启动。'
        '如帮助未声明 mode，请报告未检查，禁止回退调用旧计划。'
        '省略 mode 沿用旧客户端范围和 30 分钟审批计划；显式同范围旧计划会替换先前计划。',
    inputSchema: _selectorInput(
      properties: {
        'mode': JsonString(
          enumValues: CleanupPreviewMode.values.map((m) => m.name).toList(),
        ),
        'prepareApproval': const JsonBoolean(
          description: '仅配合 path 和 mode=workspace 或 deep 使用；true 签发相应独立审批计划',
        ),
        'preauthorized': const JsonBoolean(
          description: '仅配合 path、mode=workspace 和 prepareApproval=true。读取目录 B 授权和运行时结束证据，签发独立收尾计划。',
        ),
        'workspaceAction': const JsonString(
          enumValues: ['pause', 'resume'],
          description: '仅配合 path、mode=workspace 和 prepareApproval=true 使用',
        ),
      },
    ),
    outputSchema: const JsonObject(
      properties: {
        'project': JsonString(),
        'path': JsonString(),
        'planId': JsonString(),
        'expiresAt': JsonString(),
        'requiresApproval': JsonBoolean(),
        'preauthorized': JsonBoolean(),
        'workspaceReleasePreauthorized': JsonBoolean(),
        'candidates': JsonArray(items: JsonObject()),
        'retained': JsonArray(items: JsonObject()),
        'mode': JsonString(enumValues: ['history', 'workspace', 'deep']),
        'workspaceAction': JsonString(enumValues: ['pause', 'resume']),
        'executable': JsonBoolean(),
        'directoryStatus': JsonString(
          enumValues: [
            'available',
            'missing',
            'identityUnverified',
            'identityChanged',
          ],
        ),
        'confirmationRequired': JsonArray(items: JsonObject()),
        'unavailable': JsonArray(items: JsonObject()),
        'unassociated': JsonArray(items: JsonObject()),
      },
      required: ['requiresApproval', 'candidates', 'retained'],
      additionalProperties: false,
      extra: {
        'if': {
          'required': ['confirmationRequired'],
        },
        'then': {
          'required': [
            'path',
            'directoryStatus',
            'executable',
            'confirmationRequired',
            'unavailable',
            'unassociated',
          ],
          'properties': {
            'executable': {'const': false},
          },
          'not': {
            'anyOf': [
              {
                'required': ['planId'],
              },
              {
                'required': ['expiresAt'],
              },
            ],
          },
        },
        'else': {
          'if': {
            'required': ['mode'],
          },
          'then': {
            'required': ['path', 'executable', 'unavailable'],
            'properties': {
              'mode': {
                'enum': ['workspace', 'deep'],
              },
            },
          },
          'else': {
            'required': ['planId', 'expiresAt'],
          },
        },
      },
    ),
    annotations: _annotations('Plan Project Cleanup'),
  ),
  ToolCatalogEntry(
    name: 'project_resource_release_keep',
    domain: 'project',
    title: 'Release Resource Keep',
    description:
        '按资源记录 ID 显式解除该条镜像保留，即使 tag 已改绑到新内容。'
        '其他仍指向同一镜像 ID 的 keep 记录继续保护它；这是更新登记记录，不删除资源。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'recordId': const JsonString(
          description: 'project_get.resources 返回的资源 ID',
        ),
      },
      required: ['recordId'],
    ),
    outputSchema: const JsonObject(),
    annotations: _annotations('Release Resource Keep', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_execute',
    domain: 'project',
    title: 'Execute Approved Cleanup',
    description:
        '仅执行 agent 明确批准的计划候选 ID。使用同一管理目录或项目，执行前重查归属、'
        '身份、状态及引用，保留变化项。计划一次性消费。留存容器按完整 ID 非强制删除，保留卷和宿主挂载数据。'
        '暂停或恢复使用相应的 workspaceAction 计划，返回已读回的 changed 对象及原副本数。'
        'deep 仅在用户逐卷二次确认后提交；confirmedVolume 须与 approved 的唯一卷 ID 一致。分别读回卷或 PVC/PV 与底层数据。'
        '预授权计划须设置 preauthorized=true。approved 仅选择此计划内的子集，执行时复核目录 B 授权及运行时证据。',
    inputSchema: _selectorInput(
      properties: <String, JsonSchema>{
        'planId': const JsonString(),
        'approved': const JsonArray(
          items: JsonString(),
          description: '明确批准执行计划动作的候选资源 ID，非空且不重复',
        ),
        'preauthorized': const JsonBoolean(
          description: '仅用于同目录的预授权工作区释放计划，禁止与 confirmedVolume 并用。',
        ),
        'confirmedVolume': const JsonString(
          minLength: 1,
          description: '仅用于 deep；用户明确二次确认的原计划卷 ID。须与 approved 的唯一 ID 相同。',
        ),
      },
      required: ['planId', 'approved'],
    ),
    outputSchema: const JsonObject(
      properties: {
        'project': JsonString(),
        'path': JsonString(),
        'planId': JsonString(),
        'deleted': JsonArray(items: JsonString()),
        'workspaceAction': JsonString(enumValues: ['pause', 'resume']),
        'changed': JsonArray(items: JsonObject()),
        'alreadyAbsent': JsonArray(items: JsonString()),
        'pending': JsonArray(items: JsonString()),
        'mode': JsonString(enumValues: ['workspace', 'deep']),
        'volumes': JsonArray(items: JsonObject()),
        'preauthorized': JsonBoolean(),
        'skipped': JsonArray(items: JsonObject()),
        'failed': JsonArray(items: JsonObject()),
        'imageDeletionAudit': _imageDeletionAuditReceipts,
      },
      required: ['planId', 'deleted', 'skipped', 'failed'],
    ),
    annotations: _annotations('Execute Approved Cleanup', destructive: true),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_history_batch_plan',
    domain: 'project',
    title: 'Plan History Cleanup Across Directories',
    description: '仅为明确选定的已登记目录预览 A 级留存容器候选。别名归一，父子目录独立。逐目录返回候选、保护项与 30 分钟计划；预览不提交删除。镜像回收仍由验证换版入口处理。',
    inputSchema: const JsonObject(
      properties: {
        'paths': JsonArray(items: JsonString(minLength: 1), minItems: 1),
      },
      required: ['paths'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {'directories': JsonArray(items: JsonObject())},
      required: ['directories'],
    ),
    annotations: _annotations('Plan History Cleanup Across Directories'),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_history_batch_execute',
    domain: 'project',
    title: 'Execute Approved History Cleanup Across Directories',
    description: '一次确认各目录的 A 级候选子集。使用批量预览返回的规范路径与 planId，逐目录提交和读回。忽略未选目录，省略取消的子项。B/C 和旧计划均不可用于此入口。结果可按 path 和 planId 用 project_cleanup_records 读回。',
    inputSchema: const JsonObject(
      properties: {
        'approvals': JsonArray(
          minItems: 1,
          items: JsonObject(
            properties: {
              'path': JsonString(minLength: 1),
              'planId': JsonString(minLength: 1),
              'approved': JsonArray(
                items: JsonString(minLength: 1),
                minItems: 1,
              ),
            },
            required: ['path', 'planId', 'approved'],
            additionalProperties: false,
          ),
        ),
      },
      required: ['approvals'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {'directories': JsonArray(items: JsonObject())},
      required: ['directories'],
    ),
    annotations: _annotations(
      'Execute Approved History Cleanup Across Directories',
      destructive: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'project_startup_inventory',
    domain: 'project',
    title: 'Read Startup Inventory',
    description: '读取应用本次启动后的后台盘点快照。结果包含管理目录和已登记操作的核对状态。查询不启动盘点或执行资源操作。',
    inputSchema: const JsonObject(
      properties: _listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'status': JsonString(
          enumValues: ['notStarted', 'running', 'complete', 'partial'],
        ),
        'records': JsonArray(items: JsonObject()),
        ..._listPageOutputProperties,
      },
      required: ['status', 'records', ..._listPageRequired],
      additionalProperties: false,
    ),
    annotations: _readOnly('Read Startup Inventory'),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_records',
    domain: 'project',
    title: 'Read Retained Container Cleanup Records',
    description:
        '按绝对管理目录读取留存容器回收记录，可按 planId 过滤。'
        '待核对项补充原生 ID 的当前观察，不重复提交删除；不可读时返回 unavailable。'
        '深度清理卷记录的 volumeResult 分列原生资源、回收策略与底层数据后果。',
    inputSchema: const JsonObject(
      properties: {
        'path': JsonString(),
        'planId': JsonString(),
        ..._listPageInputProperties,
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: {
        'records': JsonArray(
          items: JsonObject(
            properties: {
              'path': const JsonString(),
              'planId': const JsonString(),
              'id': const JsonString(),
              'reference': const JsonString(),
              'source': JsonString(
                enumValues: RetainedCleanupSource.values
                    .map((s) => s.name)
                    .toList(),
              ),
              'time': const JsonString(),
              'status': JsonString(
                enumValues: RetainedCleanupStatus.values
                    .map((s) => s.name)
                    .toList(),
              ),
              'reason': const JsonString(),
              'workspaceKind': const JsonString(),
              'kubernetes': const JsonObject(),
              'progress': const JsonString(),
              'volumeResult': const JsonObject(),
              'observation': const JsonString(
                enumValues: [
                  'present',
                  'absent',
                  'unavailable',
                  'identityChanged',
                  'pending',
                ],
              ),
            },
            required: const [
              'path',
              'planId',
              'id',
              'reference',
              'source',
              'time',
              'status',
              'reason',
            ],
            additionalProperties: false,
          ),
        ),
        ..._listPageOutputProperties,
      },
      required: const ['records', ..._listPageRequired],
      additionalProperties: false,
    ),
    annotations: _readOnly('Read Retained Container Cleanup Records'),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_recheck',
    domain: 'project',
    title: 'Recheck Retained Container Cleanup',
    description:
        '按管理目录和原 planId 查询原留存容器状态，不向引擎提交删除。'
        '确认在途原生 ID 消失且登记身份匹配时结算本地登记与回执。reconciliation 为 settled 或 deferred。'
        '只有仍安全的原失败项会获得新的 planId，须用 project_cleanup_execute 重新批准。',
    inputSchema: const JsonObject(
      properties: {'path': JsonString(), 'planId': JsonString(minLength: 1)},
      required: ['path', 'planId'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'path': JsonString(),
        'originalPlanId': JsonString(),
        'planId': JsonString(),
        'expiresAt': JsonString(),
        'requiresApproval': JsonBoolean(),
        'candidates': JsonArray(items: JsonObject()),
        'records': JsonArray(items: JsonObject()),
      },
      required: [
        'path',
        'originalPlanId',
        'requiresApproval',
        'candidates',
        'records',
      ],
      additionalProperties: false,
    ),
    annotations: _annotations('Recheck Retained Container Cleanup'),
  ),
  // ---- registry（3）----
  ToolCatalogEntry(
    name: 'registry_status',
    domain: 'registry',
    title: 'Get Registry Status',
    description: '读取本地 registry 容器、HTTP 健康、端口与数据目录占用。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: _registryStatusOutput(),
    annotations: _readOnly('Get Registry Status'),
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
    annotations: _annotations('Start Local Registry', idempotent: true),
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
    annotations: _annotations(
      'Stop Local Registry',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_namespace_list',
    domain: 'kubernetes',
    title: 'List Local Kubernetes Namespaces',
    description: '列出当前已核实的本机 Kubernetes 命名空间及归属。远程或无法核实的目标会被拒绝。',
    inputSchema: const JsonObject(
      properties: _listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'target': JsonObject(),
        'namespaces': JsonArray(items: JsonObject()),
        ..._listPageOutputProperties,
      },
      required: ['target', 'namespaces', ..._listPageRequired],
    ),
    annotations: _readOnly('List Local Kubernetes Namespaces'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_namespace_register_public',
    domain: 'kubernetes',
    title: 'Register Local Kubernetes Public Namespace',
    description: '按目标 ID、名称和 UID 登记现有本机命名空间为公共区。正式提交前再次核验目标与命名空间。只写 GCM 记录，保护该命名空间免受工作区写入和回收。相同身份的既有未关联联测成员同步为公共区。',
    inputSchema: const JsonObject(
      properties: {
        'targetId': JsonString(description: '命名空间列表返回的目标 ID', minLength: 1),
        'namespace': JsonString(
          description: '命名空间名称',
          minLength: 1,
          maxLength: 63,
        ),
        'namespaceUid': JsonString(description: '命名空间列表返回的 UID', minLength: 1),
      },
      required: ['targetId', 'namespace', 'namespaceUid'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {'target': JsonObject(), 'namespace': JsonObject()},
      required: ['target', 'namespace'],
    ),
    annotations: _annotations(
      'Register Local Kubernetes Public Namespace',
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_namespace_unregister_public',
    domain: 'kubernetes',
    title: 'Unregister Local Kubernetes Public Namespace',
    description: '显式解除指定目标、名称和旧 UID 的公共区登记及其工作区保护。保留 Kubernetes 对象和联测成员，原公共区成员同步为未关联。默认核验本机目标。仅在确认原目标已失效时传 stale: true，该选项跳过目标核验，若原目标仍存在会解除其工作区保护。',
    inputSchema: const JsonObject(
      properties: {
        'targetId': JsonString(description: '已登记的本机目标 ID', minLength: 1),
        'namespace': JsonString(
          description: '已登记的命名空间名称',
          minLength: 1,
          maxLength: 63,
        ),
        'namespaceUid': JsonString(description: '已登记的命名空间 UID', minLength: 1),
        'stale': JsonBoolean(
          description: '默认 false。设为 true 时不连接集群，仅按精确身份解除本机记录。只用于确认已失效的旧目标。',
        ),
      },
      required: ['targetId', 'namespace', 'namespaceUid'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'target': JsonObject(),
        'namespace': JsonString(),
        'namespaceUid': JsonString(),
      },
      required: ['target', 'namespace', 'namespaceUid'],
    ),
    annotations: _annotations(
      'Unregister Local Kubernetes Public Namespace',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_resource_list',
    domain: 'kubernetes',
    title: 'List Local Kubernetes Resources',
    description: '读取命名空间资源状态及原生 ownerReferences。终态 Pod 的 testRecordState 标明轮次已识别或待识别。按类型及名称排序。',
    inputSchema: const JsonObject(
      properties: {
        'namespace': JsonString(
          description: '命名空间名称',
          minLength: 1,
          maxLength: 63,
        ),
        'targetId': JsonString(
          description: '命名空间列表返回的目标 ID，可用于校验目标连续性',
          minLength: 1,
        ),
        'namespaceUid': JsonString(
          description: '命名空间列表返回的 UID，可用于校验对象连续性',
          minLength: 1,
        ),
        ..._listPageInputProperties,
      },
      required: ['namespace'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'target': JsonObject(),
        'namespace': JsonObject(),
        'resources': JsonArray(items: JsonObject()),
        ..._listPageOutputProperties,
      },
      required: ['target', 'namespace', 'resources', ..._listPageRequired],
    ),
    annotations: _readOnly('List Local Kubernetes Resources'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workspace_services_start',
    domain: 'kubernetes',
    title: 'Start Local Kubernetes Workspace Services',
    description:
        '在已核实的本机 Kubernetes 目标中，为管理目录创建或复用工作区命名空间，应用项目配置中的 Deployment 和 Service。'
        '固定 Preview 换版使用 Deployment 注解 io.ghost233.gcm.rollout.mode（web 或 worker）、url（接管探针），web 还须指定 service。'
        '换版只更新固定 Deployment 的选定容器，读取 previewRollout 查看接管、排空、恢复及旧镜像保留或回收结果。'
        '记录返回的目标、命名空间和对象。测试收尾时用 kubernetes_resource_list 核对本次服务，报告继续保留或待停止的服务。'
        'Pending（如 ErrImageNeverPull）表示当前工作负载未就绪。只删除 Pod 会被控制器重建。'
        '仅在确认 Deployment 归属、无后续依赖并获得授权后，通过项目的 Kubernetes 入口缩容。'
        'GCM MCP 无专用停止工具，无法停用时按名称和原因报告待处理。',
    inputSchema: const JsonObject(
      properties: {
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'files': JsonArray(
          description: '管理目录内的 Kubernetes 配置文件绝对路径列表',
          items: JsonString(minLength: 1),
          minItems: 1,
        ),
        'targetId': JsonString(
          description: '上一次查询返回的目标 ID，可用于校验目标连续性',
          minLength: 1,
        ),
        'namespaceUid': JsonString(
          description: '预期已存在的命名空间 UID，用于防止向同名替代命名空间写入',
          minLength: 1,
        ),
      },
      required: ['directory', 'files'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'target': JsonObject(),
        'namespace': JsonObject(),
        'resources': JsonArray(items: JsonObject()),
        'previewRollout': JsonObject(description: '固定 Preview 换版与镜像历史结果'),
      },
      required: ['target', 'namespace', 'resources'],
    ),
    annotations: _annotations(
      'Start Local Kubernetes Workspace Services',
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_joint_test_bind',
    domain: 'kubernetes',
    title: 'Bind Local Kubernetes Joint Test Member',
    description:
        '将工作区清单中的 Service 或指定命名空间的既有共享依赖显式绑定到联测组。首次绑定创建组。只保存成员记录，工作区可以随后启动服务。',
    inputSchema: const JsonObject(
      properties: {
        'group': _jointTestGroupName,
        'targetId': JsonString(description: '当前已核实的目标 ID', minLength: 1),
        'service': JsonString(
          description: 'Service 名称',
          minLength: 1,
          maxLength: 63,
        ),
        'directory': JsonString(description: '工作区管理目录绝对路径', minLength: 1),
        'manifest': JsonString(
          description: '工作区内包含该 Service 的项目清单绝对路径',
          minLength: 1,
        ),
        'namespace': JsonString(
          description: '共享依赖的既有命名空间',
          minLength: 1,
          maxLength: 63,
        ),
        'namespaceUid': JsonString(
          description: '共享依赖命名空间的预期 UID',
          minLength: 1,
        ),
      },
      required: ['group', 'targetId', 'service'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'group': _jointTestGroupName,
        'targetId': JsonString(),
        'members': JsonArray(items: JsonObject()),
      },
      required: ['group', 'targetId', 'members'],
    ),
    annotations: _annotations(
      'Bind Local Kubernetes Joint Test Member',
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_joint_test_list',
    domain: 'kubernetes',
    title: 'List Local Kubernetes Joint Tests',
    description: '按名称列出本机 GCM 保存的联测组。使用联测状态工具读取成员实时状态。',
    inputSchema: const JsonObject(
      properties: _listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'groups': JsonArray(items: _jointTestGroupName),
        ..._listPageOutputProperties,
      },
      required: ['groups', ..._listPageRequired],
    ),
    annotations: _readOnly('List Local Kubernetes Joint Tests'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_joint_test_status',
    domain: 'kubernetes',
    title: 'Get Local Kubernetes Joint Test Status',
    description: '检查联测组绑定的命名空间、Service 及其 EndpointSlice 就绪状态。返回每个成员的状态与原因。',
    inputSchema: const JsonObject(
      properties: {'group': _jointTestGroupName},
      required: ['group'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'group': _jointTestGroupName,
        'targetId': JsonString(),
        'state': JsonString(enumValues: ['waiting', 'ready']),
        'members': JsonArray(items: JsonObject()),
      },
      required: ['group', 'targetId', 'state', 'members'],
    ),
    annotations: _readOnly('Get Local Kubernetes Joint Test Status'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workspace_test_start',
    domain: 'kubernetes',
    title: 'Start Local Kubernetes Workspace Test',
    description:
        '在工作区命名空间提交原生 Job。清单省略命名空间时使用当前 context 的有效命名空间。'
        '支持 NonIndexed、parallelism 为 1 的顺序多完成 Job。再次运行前核实上轮，并可能回收符合条件的旧测试 Job 和 Pod。'
        '上轮仍在运行或状态暂无法确认时拒绝提交。记录管理目录、目标、命名空间及返回的轮次 id。'
        '成功、失败或取消后，用 kubernetes_workspace_test_status 按轮次核对结果和回收状态，再结束任务。',
    inputSchema: const JsonObject(
      properties: {
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'file': JsonString(description: '管理目录内的 Job 配置绝对路径', minLength: 1),
        'keep': JsonBoolean(description: '显式保留此轮 Job 和测试 Pod，默认 false'),
        'targetId': JsonString(
          description: '预期 Kubernetes 目标 ID',
          minLength: 1,
        ),
        'namespaceUid': JsonString(description: '预期命名空间 UID', minLength: 1),
      },
      required: ['directory', 'file'],
      additionalProperties: false,
    ),
    annotations: _annotations(
      'Start Local Kubernetes Workspace Test',
      destructive: true,
    ),
    outputSchema: _kubernetesTestOutput,
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workspace_test_status',
    domain: 'kubernetes',
    title: 'Get Local Kubernetes Workspace Test Status',
    description:
        '读取工作区测试轮次的 Job 状态和可确认归属的原生 Pod，唯一结果可确认时返回 finalPod，并同步本机轮次记录。'
        '已确认的启动失败提供原因和本轮回收状态。省略轮次 ID 时查看最近一轮。'
        '收尾时用 kubernetes_workspace_test_logs 取所需日志。保留最近一轮结果和 keep 轮次。'
        '同一工作区有替代轮次实际运行并结束后，GCM 才回收符合条件的旧结果。'
        '按 cleanupState、cleanup 和 retryPodCleanup 报告仍在运行、已保留、确认已回收或待处理的资源。'
        'accepted 和 deleting 仍在处理，gone 表示原对象已不存在。',
    inputSchema: const JsonObject(
      properties: {
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'runId': JsonString(description: '测试轮次 ID', minLength: 1),
      },
      required: ['directory'],
      additionalProperties: false,
    ),
    annotations: _annotations(
      'Get Local Kubernetes Workspace Test Status',
      idempotent: true,
    ),
    outputSchema: _kubernetesTestOutput,
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workspace_test_cancel',
    domain: 'kubernetes',
    title: 'Cancel Local Kubernetes Workspace Test',
    description: '请求停止当前工作区的指定测试轮次。只有核实停止后才报告已取消并回收可核实的本轮对象。保留上一轮结果。原生挂起会由 Job 控制器终止活动 Pod。keep 保护停止后仍存在的 Job 和已结束的 Pod，可按需查看其可用日志。',
    inputSchema: const JsonObject(
      properties: {
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'runId': JsonString(description: '当前测试轮次 ID', minLength: 1),
      },
      required: ['directory', 'runId'],
      additionalProperties: false,
    ),
    annotations: _annotations(
      'Cancel Local Kubernetes Workspace Test',
      destructive: true,
      idempotent: true,
    ),
    outputSchema: _kubernetesTestOutput,
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workspace_test_logs',
    domain: 'kubernetes',
    title: 'Read Local Kubernetes Workspace Test Logs',
    description: '按需读取测试 Pod 的原生日志，最多 1000 行、256 KiB；读取前会核对并同步本机轮次记录。顺序多完成 Job 须指定 podUid；取消轮次只有确认原 Job 为单完成且仅记录一个 Pod 时可省略。多个容器时可指定容器名。',
    inputSchema: const JsonObject(
      properties: {
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'runId': JsonString(description: '测试轮次 ID', minLength: 1),
        'podUid': JsonString(description: '测试 Pod UID', minLength: 1),
        'container': JsonString(description: '容器名', minLength: 1),
      },
      required: ['directory', 'runId'],
      additionalProperties: false,
    ),
    annotations: _annotations(
      'Read Local Kubernetes Workspace Test Logs',
      idempotent: true,
    ),
    outputSchema: const JsonObject(
      properties: {
        'runId': JsonString(),
        'pod': JsonObject(),
        'logs': JsonString(),
      },
      required: ['runId', 'pod', 'logs'],
    ),
  ),
];

const _jointTestGroupName = JsonString(
  description: '联测组名称',
  minLength: 1,
  maxLength: 80,
);

const _kubernetesTestOutput = JsonObject(
  properties: {
    'id': JsonString(),
    'workspace': JsonString(),
    'targetId': JsonString(),
    'namespace': JsonString(),
    'namespaceUid': JsonString(),
    'jobName': JsonString(),
    'jobUid': JsonString(),
    'rejected': JsonBoolean(),
    'finished': JsonBoolean(),
    'keep': JsonBoolean(),
    'executed': JsonBoolean(),
    'cleanupState': JsonString(description: '本轮对象的 Kubernetes API 回收状态'),
    'cancellation': JsonString(
      description: 'requested 表示已记录停止意图，confirmed 表示已核实停止。',
    ),
    'cleanup': JsonArray(items: JsonObject()),
    'nodeResourceState': JsonString(
      description: '回收反馈仅反映 Kubernetes API。unverified 表示节点容器和磁盘状态未核实。',
    ),
    'state': JsonString(description: 'startupFailed 表示 Job 已终止且已证实测试程序未启动。'),
    'pods': JsonArray(items: JsonObject()),
    'finalPod': JsonObject(),
    'reason': JsonString(),
  },
  required: [
    'id',
    'workspace',
    'targetId',
    'namespace',
    'namespaceUid',
    'jobName',
    'rejected',
    'finished',
    'state',
    'pods',
  ],
);

/// 按域名分组（保持注册表声明顺序）。
Map<String, List<ToolCatalogEntry>> catalogByDomain() {
  final grouped = <String, List<ToolCatalogEntry>>{};
  for (final entry in kToolCatalog) {
    grouped.putIfAbsent(entry.domain, () => <ToolCatalogEntry>[]).add(entry);
  }
  return grouped;
}

/// 按名查找；未知名返回 null。
ToolCatalogEntry? catalogEntryByName(String name) {
  for (final entry in kToolCatalog) {
    if (entry.name == name) return entry;
  }
  return null;
}

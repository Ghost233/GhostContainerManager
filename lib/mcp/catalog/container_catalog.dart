/// MCP `container` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

/// Declarative catalog entries for the `container` domain.
final List<ToolCatalogEntry> containerCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'container_list',
    domain: 'container',
    title: 'List Containers',
    description:
        '列出 Docker 容器（id/dockerId/镜像/状态/健康状态/失败原因/端口/标签/网络）。'
        'label 参数为精确 key=value 过滤（如 com.docker.compose.project=web）；'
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
        ...listPageInputProperties,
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
              'dockerId': const JsonString(description: '完整 64 位 Docker 容器 ID'),
              'image': const JsonString(),
              'status': const JsonString(),
              'health': const JsonString(description: 'Docker 健康检查状态'),
              'failure': const JsonString(description: '容器启动/健康检查/退出失败摘要'),
              'kubernetesManaged': const JsonBoolean(
                description: '是否由 Kubernetes 管理的容器',
              ),
              'ports': const JsonArray(
                items: JsonObject(
                  properties: <String, JsonSchema>{
                    'hostAddress': JsonString(),
                    'hostPort': JsonInteger(),
                    'containerPort': JsonInteger(),
                    'proto': JsonString(),
                  },
                ),
              ),
              'labels': const JsonObject(),
              'createdAt': const JsonString(),
              'networks': const JsonArray(),
            },
            required: ['id', 'name', 'image', 'status'],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['containers', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Containers'),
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
    annotations: readOnlyAnnotations('Inspect Container'),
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
    annotations: readOnlyAnnotations('Read Container Logs'),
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
    annotations: readOnlyAnnotations('Container Stats'),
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
    annotations: catalogAnnotations('Create Container'),
  ),
  ToolCatalogEntry(
    name: 'container_start',
    domain: 'container',
    title: 'Start Container',
    description: '启动容器；已经处于 running 时幂等成功。可选传 dockerId 精确锁定容器身份防同名重建。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'dockerId': const JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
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
    annotations: catalogAnnotations('Start Container', idempotent: true),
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
        'dockerId': const JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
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
    annotations: catalogAnnotations('Stop Container', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'container_restart',
    domain: 'container',
    title: 'Restart Container',
    description: '按 stop 后 start 合成重启，非原子操作；停止超时时由 runtime 发送 SIGKILL。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'dockerId': const JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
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
    annotations: catalogAnnotations('Restart Container', idempotent: false),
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
    annotations: catalogAnnotations(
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
        'dockerId': const JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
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
    annotations: catalogAnnotations(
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
        'user': const JsonString(
          description: '执行命令的容器内用户（如 root、1000 或 1000:1000）',
          minLength: 1,
        ),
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
    annotations: catalogAnnotations('Execute Container Command'),
  ),
];

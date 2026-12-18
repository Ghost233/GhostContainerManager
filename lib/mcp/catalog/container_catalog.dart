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
        'name 重名会返回 CONFLICT。env 是键值对象；ports 支持 {hostIp?, host, container, proto?} '
        '对象或 [hostIp:]host:container[/tcp|udp] 字符串（如 127.0.0.1:8080:80、[::1]:8080:80）。'
        'mounts 支持 bind（默认）、volume 与 tmpfs（无需 source）；labels 是字符串标签对象。'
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
          description:
              '端口映射；支持对象（{hostIp?, host, container, proto?}，proto 缺省 tcp）'
              '或字符串（如 8080:80、127.0.0.1:8080:80、[::1]:8080:80/udp）',
          items: JsonUnion([
            JsonObject(
              properties: <String, JsonSchema>{
                'hostIp': JsonString(
                  description: '可选宿主机绑定 IP（如 127.0.0.1 或 ::1）',
                  minLength: 1,
                ),
                'host': JsonInteger(minimum: 1, maximum: 65535),
                'container': JsonInteger(minimum: 1, maximum: 65535),
                'proto': JsonString(enumValues: ['tcp', 'udp']),
              },
              required: ['host', 'container'],
              additionalProperties: false,
            ),
            JsonString(
              description: '[hostIp:]host:container[/tcp|udp]（如 127.0.0.1:8080:80、[::1]:8080:80）',
              minLength: 1,
            ),
          ]),
        ),
        'network': const JsonString(description: '目标网络名称'),
        'mounts': const JsonArray(
          description:
              '容器挂载；支持 bind（默认，source 为宿主机路径）、volume（source 为命名卷名）'
              '或 tmpfs（无需 source）。target 必须是容器内绝对路径',
          items: JsonObject(
            properties: <String, JsonSchema>{
              'type': JsonString(
                description: '挂载类型：bind（默认）、volume 或 tmpfs',
                enumValues: ['bind', 'volume', 'tmpfs'],
                defaultValue: 'bind',
              ),
              'source': JsonString(
                description: 'bind 为宿主机路径，volume 为命名卷名；tmpfs 无需填写',
                minLength: 1,
              ),
              'target': JsonString(
                description: '容器内挂载点绝对路径',
                minLength: 1,
                pattern: r'^/',
              ),
              'readonly': JsonBoolean(
                description: '是否只读挂载',
                defaultValue: false,
              ),
            },
            required: ['target'],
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
    description:
        '向容器主进程发送信号；signal 默认 KILL，也接受带 SIG 前缀形式（如 SIGKILL、TERM、INT、HUP 等）。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'id': const JsonString(description: '容器 id'),
        'signal': const JsonString(
          description: 'Unix 信号名称（如 KILL、SIGKILL、TERM、INT、HUP）',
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
  ToolCatalogEntry(
    name: 'container_pause',
    domain: 'container',
    title: 'Pause Container',
    description: '暂停运行中容器内的全部进程（docker container pause）。可选传 dockerId 精确锁定容器身份。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '容器 id', minLength: 1),
        'dockerId': JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'paused': JsonBoolean(),
      },
      required: ['id', 'paused'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Pause Container', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'container_unpause',
    domain: 'container',
    title: 'Unpause Container',
    description:
        '恢复已暂停容器内的全部进程（docker container unpause）。可选传 dockerId 精确锁定容器身份。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '容器 id', minLength: 1),
        'dockerId': JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'paused': JsonBoolean(),
      },
      required: ['id', 'paused'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Unpause Container', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'container_rename',
    domain: 'container',
    title: 'Rename Container',
    description: '重命名容器（docker container rename）。newName 须与当前名称不同且符合 Docker 容器名规则；可选传 dockerId 精确锁定容器身份。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '当前容器 id 或名称', minLength: 1),
        'newName': JsonString(description: '新容器名称', minLength: 1),
        'dockerId': JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
      },
      required: ['id', 'newName'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '重命名后的容器名称'),
        'name': JsonString(description: '重命名后的容器名称'),
        'previousId': JsonString(description: '原容器 id 或名称'),
        'newName': JsonString(description: '新容器名称'),
      },
      required: ['id', 'name', 'previousId', 'newName'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations('Rename Container', idempotent: false),
  ),
  ToolCatalogEntry(
    name: 'container_cp',
    domain: 'container',
    title: 'Copy Container Files',
    description:
        '在容器与宿主机之间复制文件或目录（docker container cp）。'
        'direction=from 从容器复制到宿主机，direction=to 从宿主机复制到容器；hostPath 必须为绝对路径。'
        '注意：可能覆盖目标路径的已有文件，调用前请确认目标路径。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '容器 id', minLength: 1),
        'direction': JsonString(
          description: '复制方向：from（容器 → 宿主机）或 to（宿主机 → 容器）',
          enumValues: ['from', 'to'],
        ),
        'containerPath': JsonString(description: '容器内文件或目录路径', minLength: 1),
        'hostPath': JsonString(
          description: '宿主机绝对文件或目录路径',
          minLength: 1,
          pattern: r'^/',
        ),
        'archive': JsonBoolean(
          description: '归档模式（保留 uid/gid 等元数据，-a）',
          defaultValue: false,
        ),
        'followLink': JsonBoolean(
          description: '跟随源路径中的符号链接（-L）',
          defaultValue: false,
        ),
        'dockerId': JsonString(
          description: '可选完整 Docker 容器 ID，用于精确锁定容器身份',
          minLength: 1,
        ),
      },
      required: ['id', 'direction', 'containerPath', 'hostPath'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'direction': JsonString(enumValues: ['from', 'to']),
        'containerPath': JsonString(),
        'hostPath': JsonString(),
        'archive': JsonBoolean(),
        'followLink': JsonBoolean(),
        'copied': JsonBoolean(),
      },
      required: [
        'id',
        'direction',
        'containerPath',
        'hostPath',
        'archive',
        'followLink',
        'copied',
      ],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Copy Container Files',
      destructive: true,
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'container_prune',
    domain: 'container',
    title: 'Prune Stopped Containers',
    description:
        '显式删除已停止的容器（docker container prune --force）。'
        '可选通过 labelFilter（key 或 key=value，映射为 label=<value>）缩小范围。'
        '属于破坏性批量操作，不会触碰运行中容器；调用前请与用户确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'labelFilter': JsonString(
          description: '可选标签过滤（key 或 key=value），将作为 label=<value> 传入 --filter',
          minLength: 1,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'deletedIds': JsonArray(items: JsonString()),
        'reclaimedBytes': JsonInteger(),
        'rawOutput': JsonString(),
      },
      required: ['deletedIds', 'rawOutput'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Prune Stopped Containers',
      destructive: true,
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'container_top',
    domain: 'container',
    title: 'List Container Processes',
    description: '只读列出运行中容器内的进程表（docker container top），返回表头与各行字段。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '容器 id', minLength: 1),
        'psArgs': JsonArray(
          description: '可选传给 ps 的额外参数数组（argv）',
          items: JsonString(minLength: 1),
        ),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'titles': JsonArray(items: JsonString()),
        'processes': JsonArray(items: JsonArray(items: JsonString())),
      },
      required: ['id', 'titles', 'processes'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('List Container Processes'),
  ),
  ToolCatalogEntry(
    name: 'container_diff',
    domain: 'container',
    title: 'Diff Container Filesystem',
    description: '只读列出容器可写层相对基础镜像的文件系统变更（docker container diff：added/A、modified/C、deleted/D）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(description: '容器 id', minLength: 1),
      },
      required: ['id'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'id': JsonString(),
        'changes': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'kind': JsonString(enumValues: ['modified', 'added', 'deleted']),
              'code': JsonString(enumValues: ['C', 'A', 'D']),
              'path': JsonString(),
            },
            required: ['kind', 'code', 'path'],
            additionalProperties: false,
          ),
        ),
      },
      required: ['id', 'changes'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Diff Container Filesystem'),
  ),
];

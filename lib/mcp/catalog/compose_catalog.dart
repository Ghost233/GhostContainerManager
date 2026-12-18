/// MCP `compose` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog_shared.dart';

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

JsonObject _composeRunOutput() => const JsonObject(
  properties: <String, JsonSchema>{
    'exitCode': JsonInteger(),
    'output': JsonString(),
    'truncated': JsonBoolean(),
  },
  required: ['exitCode', 'output', 'truncated'],
  additionalProperties: false,
);

/// Declarative catalog entries for the `compose` domain.
final List<ToolCatalogEntry> composeCatalog = <ToolCatalogEntry>[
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
        ...listPageInputProperties,
        'path': JsonString(description: '按已登记的绝对管理目录筛选容器'),
        'projectName': JsonString(description: '按 Compose 原生项目名筛选'),
        'service': JsonString(description: '按 Compose 原生服务名筛选'),
      },
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'projects': const JsonArray(),
        ...listPageOutputProperties,
      },
      required: ['projects', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Compose Projects'),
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
        ...listPageInputProperties,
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
        ...listPageOutputProperties,
      },
      required: ['events', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('Read Docker Container Events'),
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
    annotations: readOnlyAnnotations('Validate Compose Configuration'),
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
    annotations: catalogAnnotations('Compose Up', idempotent: true),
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
    annotations: catalogAnnotations('Run One-off Compose Task'),
  ),
  ToolCatalogEntry(
    name: 'compose_task_status',
    domain: 'compose',
    title: 'Read Compose Task Status',
    description: '查询本实例提交的后台任务，容器身份可核实后返回完整 ID；终态包含退出码及两路输出。',
    inputSchema: _composeTaskInput,
    outputSchema: _composeTaskOutput,
    annotations: readOnlyAnnotations('Read Compose Task Status'),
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
    annotations: readOnlyAnnotations('Wait for Compose Task'),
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
    annotations: catalogAnnotations('Cancel Compose Task', idempotent: true),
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
    annotations: catalogAnnotations('Execute in Compose Service'),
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
    annotations: readOnlyAnnotations('Read Compose Service Logs'),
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
    annotations: catalogAnnotations('Stop Compose Service', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'compose_down',
    domain: 'compose',
    title: 'Compose Down',
    description:
        '运行 docker compose down，停止并移除项目的容器与其创建的网络'
        '（removeOrphans 可同时删除孤立容器）。file 与 projectName 至少提供一项；'
        '输出为人类可读文本原样透传。'
        '警告：removeVolumes=true（默认 false，且必须提供 file）会传入 --volumes，'
        '永久删除 Compose 文件声明的命名卷及关联匿名卷数据，无法恢复，调用前须与用户明确确认。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'file': JsonString(
          description: 'compose 文件绝对路径（与 projectName 至少一项；启用 removeVolumes 或指定 path 时必填）',
        ),
        'path': JsonString(
          description: '可选已登记的绝对管理目录路径（传入时须提供 file，用于核对目录并加锁）',
          minLength: 1,
        ),
        'projectName': JsonString(description: '项目名（与 file 至少一项）'),
        'removeOrphans': JsonBoolean(
          description: '删除项目中未声明的孤立容器',
          defaultValue: false,
        ),
        'removeVolumes': JsonBoolean(
          description: '警告（破坏性）：删除 Compose 文件声明的命名卷及关联匿名卷（--volumes），会永久丢失数据；默认 false，启用时须提供 file',
          defaultValue: false,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: _composeRunOutput(),
    annotations: catalogAnnotations(
      'Compose Down',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'compose_detect',
    domain: 'compose',
    title: 'Detect Compose Plugin',
    description: '探测当前环境是否已安装可用的 Docker Compose 插件并返回摘要信息。',
    inputSchema: const JsonObject(properties: {}, additionalProperties: false),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'installed': JsonBoolean(description: 'Compose 插件是否可用'),
        'detail': JsonString(description: '插件探测输出摘要或失败原因'),
      },
      required: ['installed', 'detail'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Detect Compose Plugin'),
  ),
  ToolCatalogEntry(
    name: 'compose_build',
    domain: 'compose',
    title: 'Build Compose Services',
    description:
        '运行 docker compose build 构建或重建 Compose 服务镜像。'
        '接受与 compose_up 相同的项目选项（须提供 file 或 files）；可选指定 path 以核对已登记管理目录。'
        '输出保留尾部，超长时标记 truncated。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ...composeProjectInputProperties,
        'path': JsonString(description: '可选已登记的绝对管理目录路径', minLength: 1),
        'services': JsonArray(
          description: '可选要构建的 Compose 服务名列表；省略时构建全部含 build 的服务',
          items: JsonString(minLength: 1),
          minItems: 1,
        ),
        'noCache': JsonBoolean(
          description: '是否禁用构建缓存（--no-cache）',
          defaultValue: false,
        ),
        'pull': JsonBoolean(
          description: '构建前是否始终尝试拉取更新的基础镜像（--pull）',
          defaultValue: false,
        ),
        'buildArgs': JsonObject(
          description: '可选构建参数键值对象（--build-arg KEY=VALUE）',
          additionalProperties: JsonString(),
        ),
        'timeoutSeconds': JsonInteger(
          description: '可选构建超时秒数（默认 1200 秒）',
          minimum: 1,
          maximum: 7200,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: _composeRunOutput(),
    annotations: catalogAnnotations(
      'Build Compose Services',
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'compose_pull',
    domain: 'compose',
    title: 'Pull Compose Services',
    description:
        '运行 docker compose pull 拉取 Compose 服务关联镜像。'
        '须提供 file 或 files；可选指定 path 核对管理目录、services 缩小范围或 policy（missing/always）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ...composeProjectInputProperties,
        'path': JsonString(description: '可选已登记的绝对管理目录路径', minLength: 1),
        'services': JsonArray(
          description: '可选要拉取的 Compose 服务名列表',
          items: JsonString(minLength: 1),
          minItems: 1,
        ),
        'ignorePullFailures': JsonBoolean(
          description: '是否忽略可拉取失败的镜像（--ignore-pull-failures）',
          defaultValue: false,
        ),
        'policy': JsonString(
          description: '镜像拉取策略（--policy）',
          enumValues: ['missing', 'always'],
        ),
        'timeoutSeconds': JsonInteger(
          description: '可选拉取超时秒数（默认 1200 秒）',
          minimum: 1,
          maximum: 7200,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: _composeRunOutput(),
    annotations: catalogAnnotations('Pull Compose Services', idempotent: true),
  ),
  ToolCatalogEntry(
    name: 'compose_restart',
    domain: 'compose',
    title: 'Restart Compose Services',
    description:
        '运行 docker compose restart 重启 Compose 服务容器（须提供 file 或 files）。'
        '每次调用都会执行一轮新的重启周期（非幂等）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ...composeProjectInputProperties,
        'path': JsonString(description: '可选已登记的绝对管理目录路径', minLength: 1),
        'services': JsonArray(
          description: '可选要重启的 Compose 服务名列表',
          items: JsonString(minLength: 1),
          minItems: 1,
        ),
        'timeoutSeconds': JsonInteger(
          description: '停止阶段的优雅等待秒数（--timeout，0..3600）',
          minimum: 0,
          maximum: 3600,
        ),
        'noDeps': JsonBoolean(
          description: '不重启关联依赖服务（--no-deps）',
          defaultValue: false,
        ),
      },
      additionalProperties: false,
    ),
    outputSchema: _composeRunOutput(),
    annotations: catalogAnnotations(
      'Restart Compose Services',
      idempotent: false,
    ),
  ),
  ToolCatalogEntry(
    name: 'compose_ps',
    domain: 'compose',
    title: 'List Compose Service Containers',
    description:
        '只读运行 docker compose ps --format json 列出指定 Compose 项目的服务容器状态'
        '（id/name/service/project/image/state/status/health/exitCode/ports）。'
        '须提供 file 或 files；支持 limit/offset 分页。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        ...composeProjectInputProperties,
        'path': JsonString(description: '可选已登记的绝对管理目录路径', minLength: 1),
        'services': JsonArray(
          description: '可选要查询的 Compose 服务名列表',
          items: JsonString(minLength: 1),
          minItems: 1,
        ),
        'all': JsonBoolean(
          description: '是否包含已停止容器（--all，默认 true）',
          defaultValue: true,
        ),
        ...listPageInputProperties,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'containers': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'id': JsonString(),
              'name': JsonString(),
              'service': JsonString(),
              'project': JsonString(),
              'image': JsonString(),
              'state': JsonString(),
              'status': JsonString(),
              'health': JsonString(),
              'exitCode': JsonInteger(),
              'ports': JsonArray(
                items: JsonObject(
                  properties: <String, JsonSchema>{
                    'hostAddress': JsonString(),
                    'hostPort': JsonInteger(),
                    'containerPort': JsonInteger(),
                    'proto': JsonString(),
                  },
                ),
              ),
              'portsText': JsonString(),
            },
            required: [
              'id',
              'name',
              'service',
              'project',
              'image',
              'state',
              'status',
              'ports',
            ],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['containers', ...listPageRequired],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('List Compose Service Containers'),
  ),
  ToolCatalogEntry(
    name: 'compose_task_list',
    domain: 'compose',
    title: 'List Compose Tasks',
    description:
        '只读列出当前 GCM 实例内存中的后台 compose_run 任务（按最新提交倒序，不发起 Docker CLI 调用）。'
        '可按 project 筛选，默认包含已完成任务；支持 limit/offset 分页。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'project': JsonString(description: '可选按 Compose 项目名精确筛选', minLength: 1),
        'includeCompleted': JsonBoolean(
          description: '是否包含已退出或失败的任务（默认 true）',
          defaultValue: true,
        ),
        ...listPageInputProperties,
      },
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'tasks': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'taskId': JsonString(),
              'service': JsonString(),
              'project': JsonString(),
              'state': JsonString(),
              'containerId': JsonString(),
              'createdAt': JsonString(),
              'completed': JsonBoolean(),
              'exitCode': JsonInteger(),
              'removed': JsonBoolean(),
              'resourceWarning': JsonString(),
              'error': JsonObject(),
            },
            required: ['taskId', 'service', 'state', 'createdAt', 'completed'],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['tasks', ...listPageRequired],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('List Compose Tasks'),
  ),
];

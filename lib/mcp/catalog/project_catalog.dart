/// MCP `project` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import '../../services/directory_registry.dart';
import '../../services/project_cleanup.dart';
import 'catalog_shared.dart';

const String _prefixPattern = r'^[a-z0-9][a-z0-9.-]{0,126}$';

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

const _imageDeletionAuditReceipts = JsonArray(
  items: JsonObject(
    properties: {
      'reference': JsonString(),
      'status': JsonString(enumValues: ['recorded', 'failed']),
    },
    required: ['reference', 'status'],
  ),
);

/// Declarative catalog entries for the `project` domain.
final List<ToolCatalogEntry> projectCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'project_list',
    domain: 'project',
    title: 'List Projects',
    description:
        '列出容器 label 与 ghostcontainer.toml 发现的项目。'
        '结果按 project 升序；分页：limit（默认 50，上限 500，超限报错）+ '
        'offset（默认 0），响应带 total/returned/hasMore/nextOffset。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'projects': const JsonArray(items: JsonObject()),
        ...listPageOutputProperties,
      },
      required: ['projects', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Projects'),
  ),
  ToolCatalogEntry(
    name: 'project_get',
    domain: 'project',
    title: 'Get Project',
    description: '返回项目镜像、容器与使用状态，以及持久化资源关系 resources；project 与 path 二选一。',
    inputSchema: _selectorInput(),
    outputSchema: _projectDetailsOutput(),
    annotations: readOnlyAnnotations('Get Project'),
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
    annotations: catalogAnnotations('Init Project'),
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
    annotations: catalogAnnotations('Build Project Image'),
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
    annotations: catalogAnnotations('Test Project Image'),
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
      'Publish Project Image',
      destructive: true,
      idempotent: true,
    ),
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
    annotations: catalogAnnotations('Restore Project Image', idempotent: true),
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
    annotations: catalogAnnotations(
      'Record Project Resource',
      idempotent: true,
    ),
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations('Plan Project Cleanup'),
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
    annotations: catalogAnnotations('Release Resource Keep', idempotent: true),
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
    annotations: catalogAnnotations(
      'Execute Approved Cleanup',
      destructive: true,
    ),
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
    annotations: catalogAnnotations('Plan History Cleanup Across Directories'),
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
    annotations: catalogAnnotations(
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
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'status': JsonString(
          enumValues: ['notStarted', 'running', 'complete', 'partial'],
        ),
        'records': JsonArray(items: JsonObject()),
        ...listPageOutputProperties,
      },
      required: ['status', 'records', ...listPageRequired],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Read Startup Inventory'),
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
        ...listPageInputProperties,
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
        ...listPageOutputProperties,
      },
      required: const ['records', ...listPageRequired],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Read Retained Container Cleanup Records'),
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
    annotations: catalogAnnotations('Recheck Retained Container Cleanup'),
  ),
  ToolCatalogEntry(
    name: 'project_cleanup_preview',
    domain: 'project',
    title: 'Preview Project Cleanup',
    description:
        '专用只读目录回收预览（history/workspace/deep），不签发审批计划也不登记资源；'
        '可直接经 gcm_query 调用。需要签发审批或预授权计划时请改用 project_cleanup_plan。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'path': const JsonString(
          description: '绝对管理目录路径',
          minLength: 1,
          pattern: r'^/',
        ),
        'mode': JsonString(
          description:
              '回收预览模式：history（A 级历史）、workspace（B 级工作区释放）、deep（C 级逐卷深度清理）',
          enumValues: CleanupPreviewMode.values
              .map((m) => m.name)
              .toList(growable: false),
        ),
      },
      required: ['path', 'mode'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(),
        'mode': JsonString(enumValues: ['history', 'workspace', 'deep']),
        'executable': JsonBoolean(),
        'directoryStatus': JsonString(
          enumValues: [
            'available',
            'missing',
            'identityUnverified',
            'identityChanged',
          ],
        ),
        'requiresApproval': JsonBoolean(),
        'candidates': JsonArray(items: JsonObject()),
        'retained': JsonArray(items: JsonObject()),
        'confirmationRequired': JsonArray(items: JsonObject()),
        'unavailable': JsonArray(items: JsonObject()),
        'unassociated': JsonArray(items: JsonObject()),
      },
      required: [
        'path',
        'mode',
        'executable',
        'directoryStatus',
        'requiresApproval',
        'candidates',
        'retained',
        'confirmationRequired',
        'unavailable',
        'unassociated',
      ],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Preview Project Cleanup'),
  ),
  ToolCatalogEntry(
    name: 'directory_list',
    domain: 'project',
    title: 'List Managed Directories',
    description:
        '列出所有已登记的 GCM 管理目录及其当前状态（available/missing/identityUnverified/identityChanged）。'
        '结果按 path 升序；分页：limit（默认 50，上限 500）+ offset（默认 0）。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'directories': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'path': JsonString(),
              'status': JsonString(),
            },
            required: ['path', 'status'],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['directories', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Managed Directories'),
  ),
  ToolCatalogEntry(
    name: 'directory_register',
    domain: 'project',
    title: 'Register Managed Directory',
    description:
        '显式登记一个已存在的绝对路径为 GCM 管理目录，返回规范化后的路径。'
        '仅写入目录登记元数据：不会修改磁盘文件，也不会创建或认领任何既有/未关联的 Docker 或 Kubernetes 资源。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(
          description: '要登记的已存在绝对管理目录路径',
          minLength: 1,
          pattern: r'^/',
        ),
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(description: '规范化后的已登记目录路径'),
        'registered': JsonBoolean(),
      },
      required: ['path', 'registered'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Register Managed Directory',
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'directory_unregister',
    domain: 'project',
    title: 'Unregister Managed Directory',
    description:
        '取消登记指定管理目录（允许目录已在磁盘上缺失）。'
        '纯元数据操作：仅从 GCM 目录登记表移除记录，绝不删除磁盘文件或任何 Docker/Kubernetes 对象；'
        '若存在进行中的回收、Compose/Kubernetes 忙锁、活跃测试轮次或未完成意图将被阻止。目录本未登记时返回 removed=false。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(
          description: '要取消登记的绝对管理目录路径',
          minLength: 1,
          pattern: r'^/',
        ),
        'forceUnverifiedLegacy': JsonBoolean(
          defaultValue: false,
          description:
              '仅用于清除缺少 directoryIdentities 的旧版 v1.1.9 未完成创建意图；'
              '不会清除已核实目录身份的未完成意图，也绝不删除磁盘文件或任何 Docker/Kubernetes 运行时对象。',
        ),
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(),
        'removed': JsonBoolean(description: '是否实际移除了已有登记记录'),
      },
      required: ['path', 'removed'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Unregister Managed Directory',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'resource_protection_list',
    domain: 'project',
    title: 'List Resource Protection',
    description:
        '只读查询镜像（image）、卷（volume）或网络（network）的保护分组、归属目录、引用与保护原因；'
        '不签发、过期或替换清理审批。结果按 identity 升序并支持分页。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(
          description: '资源类型',
          enumValues: ['image', 'volume', 'network'],
        ),
        ...listPageInputProperties,
      },
      required: ['kind'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(enumValues: ['image', 'volume', 'network']),
        'resources': JsonArray(
          items: JsonObject(
            properties: <String, JsonSchema>{
              'kind': JsonString(),
              'identity': JsonString(),
              'group': JsonString(
                enumValues: [
                  'builtin',
                  'inUse',
                  'retained',
                  'pending',
                  'reclaimable',
                ],
              ),
              'groupLabel': JsonString(),
              'builtin': JsonBoolean(),
              'inUse': JsonBoolean(),
              'retained': JsonBoolean(),
              'eligible': JsonBoolean(),
              'incomplete': JsonBoolean(),
              'directoryKnown': JsonBoolean(),
              'directories': JsonArray(items: JsonString()),
              'references': JsonArray(items: JsonString()),
              'reasons': JsonArray(items: JsonString()),
            },
            required: [
              'kind',
              'identity',
              'group',
              'groupLabel',
              'builtin',
              'inUse',
              'retained',
              'eligible',
              'incomplete',
              'directoryKnown',
              'directories',
              'references',
              'reasons',
            ],
          ),
        ),
        ...listPageOutputProperties,
      },
      required: ['kind', 'resources', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Resource Protection'),
  ),
  ToolCatalogEntry(
    name: 'project_image_history',
    domain: 'project',
    title: 'List Project Image History',
    description:
        '只读查询指定管理目录的自动历史镜像回收审计记录（当前后端最多返回最近 50 条）。'
        '支持 limit/offset 分页。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(
          description: '绝对管理目录路径',
          minLength: 1,
          pattern: r'^/',
        ),
        ...listPageInputProperties,
      },
      required: ['path'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'path': JsonString(),
        'records': JsonArray(items: JsonObject()),
        ...listPageOutputProperties,
      },
      required: ['path', 'records', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Project Image History'),
  ),
  ToolCatalogEntry(
    name: 'project_build_logs',
    domain: 'project',
    title: 'Read Latest Project Build Logs',
    description: '只读读取指定项目与镜像名最近一次持久化的构建失败日志（无记录时 found 为 false）。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'project': JsonString(
          description: '项目 prefix',
          pattern: _prefixPattern,
        ),
        'name': JsonString(
          description: '构建镜像名（与 project_build 的 name 一致）',
          minLength: 1,
        ),
      },
      required: ['project', 'name'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'project': JsonString(),
        'name': JsonString(),
        'found': JsonBoolean(),
        'content': JsonString(),
      },
      required: ['project', 'name', 'found'],
      additionalProperties: false,
    ),
    annotations: readOnlyAnnotations('Read Latest Project Build Logs'),
  ),
];

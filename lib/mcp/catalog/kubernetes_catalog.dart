/// MCP `kubernetes` domain tool catalog definitions.
library;

import 'package:mcp_dart/mcp_dart.dart';

import '../../services/kubernetes_service.dart';
import 'catalog_shared.dart';

final List<String> _kubernetesKindLabels = KubernetesKind.values
    .map((k) => k.label)
    .toList(growable: false);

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

/// Declarative catalog entries for the `kubernetes` domain.
final List<ToolCatalogEntry> kubernetesCatalog = <ToolCatalogEntry>[
  ToolCatalogEntry(
    name: 'kubernetes_namespace_list',
    domain: 'kubernetes',
    title: 'List Local Kubernetes Namespaces',
    description: '列出当前已核实的本机 Kubernetes 命名空间及归属。远程或无法核实的目标会被拒绝。',
    inputSchema: const JsonObject(
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'target': JsonObject(),
        'namespaces': JsonArray(items: JsonObject()),
        ...listPageOutputProperties,
      },
      required: ['target', 'namespaces', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Local Kubernetes Namespaces'),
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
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
        ...listPageInputProperties,
      },
      required: ['namespace'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'target': JsonObject(),
        'namespace': JsonObject(),
        'resources': JsonArray(items: JsonObject()),
        ...listPageOutputProperties,
      },
      required: ['target', 'namespace', 'resources', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Local Kubernetes Resources'),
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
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
      properties: listPageInputProperties,
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: {
        'groups': JsonArray(items: _jointTestGroupName),
        ...listPageOutputProperties,
      },
      required: ['groups', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Local Kubernetes Joint Tests'),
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
    annotations: readOnlyAnnotations('Get Local Kubernetes Joint Test Status'),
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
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
    annotations: catalogAnnotations(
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
  ToolCatalogEntry(
    name: 'kubernetes_pod_logs',
    domain: 'kubernetes',
    title: 'Read Local Kubernetes Pod Logs',
    description:
        '只读读取本机 Kubernetes 命名空间中任意 Pod/容器的日志；不修改本机测试轮次记录。'
        '支持 tailLines、sinceSeconds、previous 与 timestamps。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'namespace': JsonString(
          description: '命名空间名称',
          minLength: 1,
          maxLength: 63,
        ),
        'pod': JsonString(description: 'Pod 名称', minLength: 1, maxLength: 253),
        'container': JsonString(
          description: '容器名称（多容器 Pod 时指定）',
          minLength: 1,
          maxLength: 63,
        ),
        'tailLines': JsonInteger(description: '仅返回尾部行数', minimum: 0),
        'sinceSeconds': JsonInteger(description: '仅返回最近 N 秒内的日志', minimum: 1),
        'previous': JsonBoolean(
          description: '是否读取容器上一次终止实例的日志',
          defaultValue: false,
        ),
        'timestamps': JsonBoolean(
          description: '是否在每行前附带时间戳',
          defaultValue: false,
        ),
        'targetId': JsonString(description: '预期目标 ID，用于校验目标连续性', minLength: 1),
        'namespaceUid': JsonString(
          description: '预期命名空间 UID，用于校验对象连续性',
          minLength: 1,
        ),
      },
      required: ['namespace', 'pod'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'target': JsonObject(),
        'namespace': JsonString(),
        'pod': JsonString(),
        'container': JsonString(),
        'logs': JsonString(),
      },
      required: ['target', 'namespace', 'pod', 'logs'],
    ),
    annotations: readOnlyAnnotations('Read Local Kubernetes Pod Logs'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_event_list',
    domain: 'kubernetes',
    title: 'List Local Kubernetes Events',
    description:
        '只读列出本机 Kubernetes 命名空间的事件（Events），可按 involvedObjectName 与 involvedObjectKind 过滤。'
        '支持 limit/offset 分页。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'namespace': JsonString(
          description: '命名空间名称',
          minLength: 1,
          maxLength: 63,
        ),
        'involvedObjectName': JsonString(
          description: '按关联对象名称过滤',
          minLength: 1,
        ),
        'involvedObjectKind': JsonString(
          description: '按关联对象类型（Kind）过滤，如 Pod、Deployment',
          minLength: 1,
        ),
        'targetId': JsonString(description: '预期目标 ID', minLength: 1),
        'namespaceUid': JsonString(description: '预期命名空间 UID', minLength: 1),
        ...listPageInputProperties,
      },
      required: ['namespace'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'target': JsonObject(),
        'namespace': JsonObject(),
        'events': JsonArray(items: JsonObject()),
        ...listPageOutputProperties,
      },
      required: ['target', 'namespace', 'events', ...listPageRequired],
    ),
    annotations: readOnlyAnnotations('List Local Kubernetes Events'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_resource_get',
    domain: 'kubernetes',
    title: 'Get Local Kubernetes Resource',
    description:
        '只读读取本机 Kubernetes 单个资源的原始 JSON 对象（含 metadata.uid 与 metadata.resourceVersion）。'
        'Secret 的 data 与 stringData 默认脱敏为 [REDACTED] 并移除 last-applied-configuration 注解；'
        '仅在通过 gcm_call 显式传 includeSecretData: true 时返回明文/原始值（gcm_query 会拒绝，且禁止读取系统命名空间 Secret 明文）。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(
          description: '资源类型（Kind）',
          enumValues: _kubernetesKindLabels,
        ),
        'namespace': const JsonString(
          description: '命名空间名称',
          minLength: 1,
          maxLength: 63,
        ),
        'name': const JsonString(
          description: '资源名称',
          minLength: 1,
          maxLength: 253,
        ),
        'includeSecretData': const JsonBoolean(
          description:
              '默认 false（Secret 的 data/stringData 脱敏）；设为 true 才返回原始 Secret 数据',
          defaultValue: false,
        ),
        'targetId': const JsonString(description: '预期目标 ID', minLength: 1),
        'namespaceUid': const JsonString(
          description: '预期命名空间 UID',
          minLength: 1,
        ),
      },
      required: ['kind', 'namespace', 'name'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'target': JsonObject(),
        'namespace': JsonObject(),
        'resource': JsonObject(),
      },
      required: ['target', 'namespace', 'resource'],
    ),
    annotations: readOnlyAnnotations('Get Local Kubernetes Resource'),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workload_scale',
    domain: 'kubernetes',
    title: 'Scale Local Kubernetes Workload',
    description:
        '按 uid 与 resourceVersion 前置条件对本机 Kubernetes 的 Deployment 或 StatefulSet 执行扩缩容'
        '（replicas 可为 0）。拒绝系统命名空间。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(
          description: '工作负载类型',
          enumValues: ['Deployment', 'StatefulSet'],
        ),
        'namespace': JsonString(
          description: '命名空间名称（不可为系统命名空间）',
          minLength: 1,
          maxLength: 63,
        ),
        'name': JsonString(description: '工作负载名称', minLength: 1, maxLength: 253),
        'replicas': JsonInteger(description: '目标副本数（>= 0）', minimum: 0),
        'uid': JsonString(description: '前置条件：资源 UID', minLength: 1),
        'resourceVersion': JsonString(
          description: '前置条件：资源 resourceVersion',
          minLength: 1,
        ),
        'targetId': JsonString(description: '预期目标 ID', minLength: 1),
        'namespaceUid': JsonString(description: '预期命名空间 UID', minLength: 1),
      },
      required: [
        'kind',
        'namespace',
        'name',
        'replicas',
        'uid',
        'resourceVersion',
      ],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{'resource': JsonObject()},
      required: ['resource'],
    ),
    annotations: catalogAnnotations(
      'Scale Local Kubernetes Workload',
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workload_restart',
    domain: 'kubernetes',
    title: 'Rollout Restart Local Kubernetes Workload',
    description:
        '按 uid 与 resourceVersion 前置条件触发 Deployment、StatefulSet 或 DaemonSet 的滚动重启'
        '（写入 kubectl.kubernetes.io/restartedAt 注解）。拒绝系统命名空间。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(
          description: '工作负载类型',
          enumValues: ['Deployment', 'StatefulSet', 'DaemonSet'],
        ),
        'namespace': JsonString(
          description: '命名空间名称（不可为系统命名空间）',
          minLength: 1,
          maxLength: 63,
        ),
        'name': JsonString(description: '工作负载名称', minLength: 1, maxLength: 253),
        'uid': JsonString(description: '前置条件：资源 UID', minLength: 1),
        'resourceVersion': JsonString(
          description: '前置条件：资源 resourceVersion',
          minLength: 1,
        ),
        'targetId': JsonString(description: '预期目标 ID', minLength: 1),
        'namespaceUid': JsonString(description: '预期命名空间 UID', minLength: 1),
      },
      required: ['kind', 'namespace', 'name', 'uid', 'resourceVersion'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{'resource': JsonObject()},
      required: ['resource'],
    ),
    annotations: catalogAnnotations(
      'Rollout Restart Local Kubernetes Workload',
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_resource_delete',
    domain: 'kubernetes',
    title: 'Delete Local Kubernetes Resource',
    description:
        '按 uid 与 resourceVersion 前置条件删除本机 Kubernetes 单个资源。'
        '拒绝系统命名空间；先通过 kubernetes_resource_get 获取最新 uid 与 resourceVersion 并获得用户确认。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(
          description: '资源类型（Kind）',
          enumValues: _kubernetesKindLabels,
        ),
        'namespace': const JsonString(
          description: '命名空间名称（不可为系统命名空间）',
          minLength: 1,
          maxLength: 63,
        ),
        'name': const JsonString(
          description: '资源名称',
          minLength: 1,
          maxLength: 253,
        ),
        'uid': const JsonString(description: '前置条件：资源 UID', minLength: 1),
        'resourceVersion': const JsonString(
          description: '前置条件：资源 resourceVersion',
          minLength: 1,
        ),
        'propagationPolicy': const JsonString(
          description: '级联删除策略，默认 Background',
          enumValues: ['Background', 'Foreground', 'Orphan'],
          defaultValue: 'Background',
        ),
        'targetId': const JsonString(description: '预期目标 ID', minLength: 1),
        'namespaceUid': const JsonString(
          description: '预期命名空间 UID',
          minLength: 1,
        ),
      },
      required: ['kind', 'namespace', 'name', 'uid', 'resourceVersion'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'kind': JsonString(),
        'namespace': JsonString(),
        'name': JsonString(),
        'uid': JsonString(),
        'deleted': JsonBoolean(),
      },
      required: ['kind', 'namespace', 'name', 'uid', 'deleted'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Delete Local Kubernetes Resource',
      destructive: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_terminal_pods_cleanup',
    domain: 'kubernetes',
    title: 'Cleanup Terminal Kubernetes Pods',
    description:
        '预览或按批准的 UID 列表删除命名空间中的终态 Pod（Succeeded/Failed/Evicted），自动跳过正在终止及受保护/活动测试轮次的 Pod。'
        '默认 dryRun: true 仅预览候选；设为 false 时仅删除出现在 approvedUids 中的候选（具破坏性）。拒绝系统命名空间。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'namespace': JsonString(
          description: '命名空间名称（不可为系统命名空间）',
          minLength: 1,
          maxLength: 63,
        ),
        'dryRun': JsonBoolean(
          description: '默认 true（仅预览）；设为 false 才按 approvedUids 删除',
          defaultValue: true,
        ),
        'approvedUids': JsonArray(
          description: '获批删除的终态 Pod UID 列表（仅 dryRun=false 时生效）',
          items: JsonString(minLength: 1),
        ),
        'targetId': JsonString(description: '预期目标 ID', minLength: 1),
        'namespaceUid': JsonString(description: '预期命名空间 UID', minLength: 1),
      },
      required: ['namespace'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'target': JsonObject(),
        'namespace': JsonObject(),
        'dryRun': JsonBoolean(),
        'candidates': JsonArray(items: JsonObject()),
        'deletedUids': JsonArray(items: JsonString()),
        'skipped': JsonArray(items: JsonObject()),
      },
      required: [
        'target',
        'namespace',
        'dryRun',
        'candidates',
        'deletedUids',
        'skipped',
      ],
    ),
    annotations: catalogAnnotations(
      'Cleanup Terminal Kubernetes Pods',
      destructive: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_joint_test_unbind',
    domain: 'kubernetes',
    title: 'Unbind Local Kubernetes Joint Test Member',
    description: '从本机 GCM 联测组中解除指定工作区目录的成员绑定；若组内无剩余成员则一并移除空联测组。不删除集群资源。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'group': _jointTestGroupName,
        'directory': JsonString(description: '工作区管理目录绝对路径', minLength: 1),
      },
      required: ['group', 'directory'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'group': _jointTestGroupName,
        'directory': JsonString(),
        'removed': JsonBoolean(),
      },
      required: ['group', 'directory', 'removed'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Unbind Local Kubernetes Joint Test Member',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_joint_test_delete',
    domain: 'kubernetes',
    title: 'Delete Local Kubernetes Joint Test Group',
    description: '删除本机 GCM 保存的指定联测组记录。不删除集群中的任何 Kubernetes 资源。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{'group': _jointTestGroupName},
      required: ['group'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'group': _jointTestGroupName,
        'removed': JsonBoolean(),
      },
      required: ['group', 'removed'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Delete Local Kubernetes Joint Test Group',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_workspace_test_abandon',
    domain: 'kubernetes',
    title: 'Abandon Local Kubernetes Workspace Test Run',
    description:
        '将指定工作区中已卡住/失联的活动测试轮次在本地标记为已结束（cancelled/gone），不删除集群对象。'
        '默认会核验集群目标一致且对应 Job 已不存在；仅在确认集群已重建或不可达时传 forceStale: true。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'runId': JsonString(description: '测试轮次 ID', minLength: 1),
        'forceStale': JsonBoolean(
          description: '默认 false；设为 true 跳过集群目标与 Job 存在性核验',
          defaultValue: false,
        ),
      },
      required: ['directory', 'runId'],
      additionalProperties: false,
    ),
    outputSchema: _kubernetesTestOutput,
    annotations: catalogAnnotations(
      'Abandon Local Kubernetes Workspace Test Run',
      destructive: true,
      idempotent: true,
    ),
  ),
  ToolCatalogEntry(
    name: 'kubernetes_namespace_unregister_stale',
    domain: 'kubernetes',
    title: 'Unregister Stale Workspace Kubernetes Namespace',
    description:
        '注销工作区在本机登记的失效 Kubernetes 命名空间记录（不删除集群对象）。'
        '默认 verifyCluster: true 核验匹配记录在集群中已不存在；仅在确认记录已失效时设为 false。',
    inputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'directory': JsonString(description: '绝对管理目录', minLength: 1),
        'targetId': JsonString(description: '可选目标 ID 过滤', minLength: 1),
        'namespaceUid': JsonString(description: '可选命名空间 UID 过滤', minLength: 1),
        'verifyCluster': JsonBoolean(
          description: '默认 true（核验集群中已不存在）；设为 false 跳过集群核验',
          defaultValue: true,
        ),
      },
      required: ['directory'],
      additionalProperties: false,
    ),
    outputSchema: const JsonObject(
      properties: <String, JsonSchema>{
        'directory': JsonString(),
        'targetId': JsonString(),
        'namespaceUid': JsonString(),
        'removed': JsonBoolean(),
      },
      required: ['directory', 'removed'],
      additionalProperties: false,
    ),
    annotations: catalogAnnotations(
      'Unregister Stale Workspace Kubernetes Namespace',
      destructive: true,
      idempotent: true,
    ),
  ),
];

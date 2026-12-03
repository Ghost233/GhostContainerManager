# MCP 工具契约

MCP 协议只注册 `gcm_help` 与 `gcm_call`。业务名称、schema、风险注解和示例的唯一来源是 `lib/mcp/tool_catalog.dart`；处理函数由同一注册表绑定，调用前校验参数。帮助目录携带 catalogRevision，变化后重新获取。

| 领域 | 业务工具 |
|---|---|
| system | `system_status`, `system_start`, `system_stop` |
| container | `container_list`, `container_inspect`, `container_stats`, `container_logs`, `container_create`, `container_start`, `container_stop`, `container_restart`, `container_kill`, `container_delete`, `container_exec` |
| image | `image_list`, `image_inspect`, `image_delete`, `image_delete_audit`, `image_pull`, `image_save`, `image_load` |
| mount | `mount_list`, `mount_inspect` |
| network | `network_list`, `network_get` |
| compose | `compose_list`, `compose_events`, `compose_config`, `compose_up`, `compose_run`, `compose_task_status`, `compose_task_wait`, `compose_task_cancel`, `compose_exec`, `compose_logs`, `compose_stop`, `compose_down` |
| project | `project_list`, `project_get`, `project_init`, `project_build`, `project_test`, `project_reclaim`, `project_publish`, `project_restore`, `project_resource_record`, `project_resource_release_keep`, `project_cleanup_plan`, `project_cleanup_execute` |
| registry | `registry_status`, `registry_start`, `registry_stop` |
| kubernetes | `kubernetes_namespace_list`, `kubernetes_resource_list`, `kubernetes_workspace_services_start`, `kubernetes_workspace_test_start`, `kubernetes_workspace_test_status`, `kubernetes_workspace_test_cancel`, `kubernetes_workspace_test_logs`, `kubernetes_joint_test_bind`, `kubernetes_joint_test_list`, `kubernetes_joint_test_status` |

## Docker 行为

容器、镜像、网络、构建和编排使用标准 Docker CLI，沿用现有 context 和端点。Compose 使用标准 Docker Compose，项目与服务标签为 `com.docker.compose.project`、`com.docker.compose.service`。项目维护 Compose 固定运行参数；直接入口的实际参数须一致。

`container_list` 返回的 `id` 可直接用于 `container_inspect`、`container_exec`、`container_logs` 和 `container_stop`。创建容器时，名称仍限 63 字符。

`container_logs` 一次性读取容器日志。`tail` 默认 100 行，`since` 接受 Docker 支持的时间戳、Unix 时间或相对时长。`stdout` 和 `stderr` 各最多 64 KiB，保留 Docker 原始时间戳。任一输出超限时，`truncated` 为 `true`。可将时间戳原样传回 `since` 续读。

镜像接受 name:tag、name@sha256:digest 与镜像 ID。Dockerfile 大小不设固定上限。挂载聚合支持 bind、volume、tmpfs，卷由引擎管理，不能把远程引擎路径当宿主路径。

`system_status` 返回真实连接与版本信息；`system_start` 仅检查当前连接；`system_stop` 明确返回不支持通用引擎停止。引擎安装、启停和数据目录由外部管理。

`compose_config` 默认 `mode: "static"`，只校验现有绝对本地路径的 Compose 文件（`file`），不展开变量、不加载外部环境文件，也不启动或连接引擎。可选 `summary:true` 只返回服务名和隔离设置，不返回原始 YAML、镜像配置或宿主机路径。拒绝符号链接、include、extends、env_file、label_file 等外部引用。

显式 `mode: "effective"` 使用 `docker compose config --format json`。传 `file` 或有序的 `files`，可另传有序 `envFiles`、`profiles` 和 `projectName`。文件参数使用 Docker CLI 所在主机的绝对路径。返回 `valid: true` 与 `config`，其中字段保留 Compose 渲染后的原值，包括环境变量值。校验失败使用统一的结构化工具错误。

`compose_up` 复用生效配置的文件、环境文件、profiles 和项目名。`services` 选择启动目标，`noDeps`、`wait` 和 `forceRecreate` 对应原生 Compose 参数。`build`、`noBuild` 与 `pull` 控制构建和拉取，`dryRun` 使用 Compose 全局参数。

传入绝对管理目录 `path` 后，GCM 核对实际 Compose 项目和目录归属，并登记此次创建的完整容器 ID。`wait` 失败也会登记已创建且归属可核实的容器。目录模式省略 `pull` 时采用 Compose 配置的拉取策略。省略 `path` 的调用继续使用 `missing` 作为默认拉取策略。

`compose_list` 可按 `path`、`projectName` 和 `service` 过滤。返回容器 ID、运行状态及 Docker 原生 `health`。容器没有健康检查时，`health` 为 `null`。

`compose_events` 查询 Docker 当前端点已保留的 `create`、`start`、`die` 和 `oom` 事件。可叠加 `projectName`、`service`、完整 `containerId` 及绝对管理目录 `path`。目录以完整容器 ID 的登记归属为准，符号链接别名与规范路径等价，独立登记的父目录和子目录分别匹配。容器回收后仍可按项目、服务或旧 ID 查到 Docker 尚保留的事件。使用 `path` 时还需存在该 ID 的归属登记。

`since` 接受 Docker 时间戳、Unix 时间及相对时长，省略时读取全部保留历史，查询截至调用时。`events` 按 Docker 返回顺序应用 `limit` / `offset`。每条记录包含 `action`、`containerId`、Docker Unix 秒 `time` 和保留完整精度的十进制纳秒字符串 `timeNano`。名称、镜像引用、Compose 项目和服务随 Docker 提供，`die` 事件带 Docker 提供的 `exitCode` 和 `execDuration`。历史随引擎保留范围变化。

`compose_exec`、`compose_logs` 和 `compose_stop` 使用相同的 Compose 输入，并核对管理目录 `path` 与项目归属。三者均要求 `service`。

`compose_run` 使用相同的管理目录、项目和服务输入，沿用服务网络、挂载和环境。`entrypoint` 和 `command` 可分别覆盖入口点与 argv。`stdin` 一次性传入 UTF-8 文本后关闭，任务始终以非 TTY 执行。`volumes` 逐项传给原生 `--volume`。`noDeps: true` 跳过依赖启动。

任务正常退出后，`compose_run` 返回完整 Docker `containerId`、经运行时核验的 `exitCode`、`stdout`、`stderr` 和 `truncated`。非零退出也返回上述结果。两路输出各最多 64 KiB，并保留 Compose 的诊断。默认取得退出证据后按完整 ID 回收任务容器，`removed` 表示回收是否确认。`rm: false` 按管理目录登记退出的容器，可用 `compose_list` 查询 ID，并从指定的原生挂载获取产物。回收或登记未确认时，`resourceWarning` 与任务结果一同返回。

传入 `background: true` 提交后台任务，立即返回 `taskId` 和 `state: "starting"`。用 `compose_task_status` 查询，Docker 容器身份核实后会返回完整 `containerId`。`compose_task_wait` 等待实际退出，返回退出码、日志及回收结果。任务记录保存在当前 GCM 进程内。

`compose_task_cancel` 按 `taskId` 核对容器身份后调用 Docker 停止，返回已验证的退出结果。`stopStatus` 为 `stopConfirmed` 时表示 Docker 已确认停止请求，为 `alreadyExited` 时表示目标已有退出证据，为 `exitConfirmed` 时表示已观察到退出但停止请求未获确认。

`compose_exec` 接收 `command` 参数数组。默认副本由 Compose 选择，也可指定 `index`。返回 `exitCode`、`stdout`、`stderr` 和 `truncated`。

`compose_logs` 默认聚合服务的副本日志，可用 `index` 指定副本。`tail` 默认每容器 100 行，`since` 可传回原始时间戳续读。日志保留 Compose 的容器前缀和时间戳。服务执行与日志的 stdout、stderr 各最多 64 KiB。

`compose_stop` 按 Compose 原生服务范围停止容器，保留这些容器供后续检查和读日志。

`compose_down` 使用标准 down，removeOrphans 删除孤立容器，不表示保留网络。默认不删除持久卷。

## 本机 Kubernetes

`kubernetes_namespace_list` 返回当前目标的 context、API 地址、目标 ID，以及按名称排序的命名空间。命名空间条目包含 UID、已知阶段与归属类别。`kube-system`、`kube-public`、`kube-node-lease` 归为系统。其他命名空间按目标 ID 和命名空间 UID 查询 GCM 归属，已登记的工作区和公共区分别显示 `workspace` 和 `public`，缺少记录时显示 `unassociated`。

`kubernetes_resource_list` 接受 `namespace`，分页返回 Deployment、ReplicaSet、Job、Pod 和 Service。原生 `ownerReferences` 保留 UID、API 版本、对象类型、名称和控制器标志。Pod 返回可读取的阶段、就绪状态、原因和终止标记。可传上一次查询返回的 `targetId` 与 `namespaceUid`，身份变化时返回 `CONFLICT`。两项查询均采用现有 `limit` / `offset` 分页。

`kubernetes_workspace_services_start` 接受绝对管理目录 `directory` 与该目录内配置文件的绝对路径列表 `files`，可选 `targetId` 和 `namespaceUid` 核对已知目标与命名空间。配置接受原生 `apps/v1` Deployment 与 `v1` Service，所有对象须指向同一命名空间。清单省略 `metadata.namespace` 时使用当前 kubeconfig context 的命名空间。GCM 为该目录创建或复用工作区命名空间并应用配置。

启动成功返回实际 `target`、带 UID 和归属的 `namespace`，以及本次应用的 `resources`。需要查看实时对象状态时，用返回的目标 ID 和命名空间 UID 调用 `kubernetes_resource_list`。Deployment 的 `ready` 取自当前代的原生 Available 条件。应用多个对象时，已成功的写入会保留，修正配置后可重试。

### 工作区测试

`kubernetes_workspace_test_start` 接受绝对管理目录 `directory`、目录内原生 `batch/v1` Job 清单的绝对路径 `file`，以及可选的 `keep`、`targetId` 和 `namespaceUid`。仅有 Job 的工作区可在清单中明确指定允许关联的既有命名空间。GCM 在提交前登记轮次和归属，并拒绝会自动回收结果的 `ttlSecondsAfterFinished`。上轮仍在运行或状态无法确认时，启动请求会被拒绝。若提交响应丢失，先查询轮次状态。

`kubernetes_workspace_test_status` 接受 `directory` 和可选的 `runId`，省略时读取最近一轮。返回轮次 `id`、状态和当前可读的原生 Pod。能够确认最终 Pod 时返回 `finalPod`。确认未启动时返回 `startupFailed` 和原因，停止状态暂无法确认时保留资源。`kubernetes_workspace_test_logs` 接受 `directory`、`runId` 及可选的 `podUid` 和 `container`，按需返回运行时仍可提供的原生日志。

`kubernetes_workspace_test_cancel` 接受 `directory` 和当前 `runId`。原生挂起会让 Job 控制器终止活动 Pod。GCM 核实停止后才报告 `cancelled` 并处理本轮对象，上一轮结果继续保留。`keep` 保护停止后仍存在的 Job 和已结束的 Pod。

当前轮次回收通过 `cleanupState` 反馈，旧轮通过 `cleanup` 反馈，同轮重试 Pod 通过 `retryPodCleanup` 反馈。`accepted`、`deleting` 和 `gone` 分别表示接受请求、对象仍在删除和原对象已不存在。`nodeResourceState: unverified` 表示节点容器及磁盘状态尚未核实。资源列表将证据不足的终态 Pod 标为 `testRecordState: pendingIdentification`，这些对象继续保留。

### 联测服务

调用 `kubernetes_joint_test_bind` 时提供 `group`、已核实的 `targetId` 和 Service 名称 `service`。工作区成员还需提供 `directory` 和包含该 Service 的 `manifest`。既有共享依赖需提供 `namespace` 和 `namespaceUid`，其原有归属随成员展示。绑定写入 GCM 的本地成员记录。各工作区使用自己的项目配置和连接地址启动服务。

`kubernetes_joint_test_list` 分页列出本地组名。`kubernetes_joint_test_status` 接受 `group` 并读取成员实时状态及原因。成员尚未启动或缺少就绪 EndpointSlice 时显示 `waiting`，全部成员有匹配 Service UID 的就绪端点时显示 `ready`。状态来自 Kubernetes 端点；项目实际连通性由项目测试验证。

当前版本通过 OrbStack 生成的配置、本机回环监听进程和 TLS 身份核实目标，沿用 kubeconfig 当前 context 并直接访问已核实的 API。远程目标、转发监听和缺少本机核实依据的目标返回 `RUNTIME_UNAVAILABLE`。页面和 MCP 共用目标核实和服务入口。

## 镜像归档

- `image_save` 接受镜像 `reference` 与本机绝对 `path`（`.tar`）。调用标准 `docker image save`，不覆盖已有文件，返回 `context`、`bytes` 和 `sha256`。镜像详情页「导出镜像」可以复制摘要。
- `image_load` 接受同一归档的 `path`、导出时记录的 `expectedSha256` 及 `confirmTagChanges:true`。GCM 对临时副本重新校验后才执行 `docker image load`；校验不通过不会触及镜像。成功返回 Docker context 与 Docker 报告的已加载引用，不启动容器。Docker 可能覆盖归档中的同名 tag，调用前确认目标 context 与 tag。
- 文件始终在 **GCM 所在电脑** 上，不是远程 Docker 主机的路径。远程 context 由 Docker CLI 传输归档。导入前确认本机临时目录有足够容纳一份归档的空间。导入超时或连接中断后先检查目标镜像，不能直接假定未导入或重试。

## 结果与资源保护

通过 `gcm_call` 调用 `image_delete_audit`，用 `since` 和 `until` 指定包含边界的 RFC 3339 时间范围。可按 `project`、`reference`、`imageId` 与 `result` 精确匹配，多个条件同时生效。`result` 接受 `deleted`、`retained` 或 `failed`。记录按时间倒序排列，同一时间先返回后写入的记录。分页使用现有 `limit` / `offset` 契约。

每条记录包含 UTC `time`、`source`、`project`、`reference`、`imageId`、`reason` 与 `result`。项目归属不明确或操作未取得完整镜像 ID 时，相应字段为 `null`。被参数校验拒绝的镜像引用不写入数据库。审计保存于 GCM 本机的 SQLite 数据库，已删除镜像仍可查询。首次建库前查询返回空页，查询本身不初始化数据库。启动和本机零点检查七天保留期，每自然日最多清理一次。

`image_delete` 在真实结果旁返回 `auditStatus`（`recorded` 或 `failed`）。项目清理、回收和发布返回 `imageDeletionAudit`，逐引用给出审计状态。发布失败回滚的审计状态随原错误返回。计划和 dry-run 不写审计。

协议错误留在 JSON-RPC；业务失败返回 isError 和结构化 error（code/message/hint/source）。exec 和测试的非零退出保留为结果数据，超时和取消不计为通过。源数据与原始错误用于诊断，不把清理失败覆盖为业务成功。

每个项目登记资源身份、依赖和替代关系。`project_cleanup_plan` 不删除资源；`project_cleanup_execute` 只接受计划内明确批准的 ID，并重新核对身份、状态、引用和保留标记。运行中的旧容器不被强制停止。清单外资源、持久数据和依赖缓存不会因创建新资源被全局清理。

前台或后台 `compose_run` 使用 `rm: false` 时，退出的容器按完整 ID 登记在管理目录。取回结果后，通过 `project_resource_record` 传入 `path`、`kind: "container"`、完整 ID 作为 `reference`、`purpose` 和 `resultsCollected: true`，确认这次退出的产物已收集。容器再次运行并退出后需要重新确认。

用 `project_cleanup_plan` 的 `path` 预览该目录下的留存容器。将计划的 `planId`、同一 `path` 和明确批准的候选 ID 列表 `approved` 传给 `project_cleanup_execute`。执行前重查目录归属、退出状态、产物确认和引用，再按完整 ID 删除满足条件的容器。

镜像 `keep` 按运行时镜像 ID 生效，覆盖该内容的全部标签、摘要引用与 ID。显式 `project` 可登记没有目录配置的项目，省略 `keep` 沿用原值。用 `project_resource_release_keep` 按记录 ID 解除保留。具体删除入口及返回字段见 [项目工作流](project-workflow.md#镜像保留)。

依赖镜像与缓存按输入复用，SDK 提前准备，最终组装和启动时不安装 SDK；临时测试数据留在容器内，先取回结果再清理。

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
| project | `project_list`, `project_get`, `project_init`, `project_build`, `project_test`, `project_reclaim`, `project_publish`, `project_restore`, `project_resource_record`, `project_resource_release_keep`, `project_cleanup_plan`, `project_cleanup_execute`, `project_cleanup_records`, `project_cleanup_recheck`, `project_startup_inventory` |
| registry | `registry_status`, `registry_start`, `registry_stop` |
| kubernetes | `kubernetes_namespace_list`, `kubernetes_namespace_register_public`, `kubernetes_namespace_unregister_public`, `kubernetes_resource_list`, `kubernetes_workspace_services_start`, `kubernetes_workspace_test_start`, `kubernetes_workspace_test_status`, `kubernetes_workspace_test_cancel`, `kubernetes_workspace_test_logs`, `kubernetes_joint_test_bind`, `kubernetes_joint_test_list`, `kubernetes_joint_test_status` |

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

`kubernetes_namespace_register_public` 接受列表中的 `targetId`、命名空间名称 `namespace` 和 `namespaceUid`。桌面可选中活跃的未关联命名空间并确认登记。GCM 重新核验身份后，仅写入本机归属记录。系统命名空间、已归属工作区及已替换的命名空间会被拒绝。重复登记同一身份会返回同一公共区。公共区可作为联测共享依赖，禁止通过工作区写入或回收。查询列表不会登记公共区。

登记时，目标、命名空间名称和 UID 均匹配的既有未关联联测成员会同步标为公共区，原 Service 绑定和 UID 保留。GCM 持有归属记录锁，并在正式写入前再次核验本机目标、命名空间身份和可用状态。复核失败时，正式归属文件及联测成员分类保持原样。

`kubernetes_namespace_unregister_public` 需显式提供已登记的 `targetId`、`namespace` 和 `namespaceUid`。桌面可选中现有公共区并确认解除。解除会移除 GCM 的公共区保护，并将相同身份的公共区联测成员改回未关联。原生 Kubernetes 对象无需改动。原命名空间已删除或已由同名新 UID 替代时，可通过 MCP 使用原登记返回的三项身份精确解除。当前目标必须仍可核实，替代命名空间的归属保持原样。

原目标永久不可达或已重置时，确认旧目标失效后可在 MCP 显式传 `stale: true`。GCM 不连接任何集群，在本机事务中只解除与三项身份完全匹配的旧记录，并同步其既有联测成员。返回的 `target` 只包含原记录的 `id`。如果原目标仍存在，该选项会解除其工作区保护，请只对确认失效的目标使用。

存在公共区记录时，本机归属库使用 v6，旧版 GCM 会拒绝读取。最后一条公共区记录解除后，归属库恢复到兼容 v5 的格式，保留其他归属、测试轮次和联测记录。

`kubernetes_resource_list` 接受 `namespace`，分页返回 Deployment、ReplicaSet、Job、Pod 和 Service。原生 `ownerReferences` 保留 UID、API 版本、对象类型、名称和控制器标志。Pod 返回可读取的阶段、就绪状态、原因和终止标记。可传上一次查询返回的 `targetId` 与 `namespaceUid`，身份变化时返回 `CONFLICT`。两项查询均采用现有 `limit` / `offset` 分页。

`kubernetes_workspace_services_start` 接受绝对管理目录 `directory` 与该目录内配置文件的绝对路径列表 `files`，可选 `targetId` 和 `namespaceUid` 核对已知目标与命名空间。配置接受原生 `apps/v1` Deployment 与 `v1` Service，所有对象须指向同一命名空间。清单省略 `metadata.namespace` 时使用当前 kubeconfig context 的命名空间。GCM 为该目录创建或复用工作区命名空间并应用配置。

启动成功返回实际 `target`、带 UID 和归属的 `namespace`，以及本次应用的 `resources`。需要查看实时对象状态时，用返回的目标 ID 和命名空间 UID 调用 `kubernetes_resource_list`。Deployment 的 `ready` 取自当前代的原生 Available 条件。应用多个对象时，已成功的写入会保留，修正配置后可重试。

### 工作区测试

`kubernetes_workspace_test_start` 接受绝对管理目录 `directory`、目录内原生 `batch/v1` Job 清单的绝对路径 `file`，以及可选的 `keep`、`targetId` 和 `namespaceUid`。清单省略命名空间时使用当前 context 的有效命名空间，首次运行可登记允许关联的既有命名空间。支持 `NonIndexed`、`parallelism: 1` 且 `completions` 为正整数的 Job。GCM 在提交前登记轮次和归属，并拒绝会自动回收结果的 `ttlSecondsAfterFinished`。上轮仍在运行或状态无法确认时，启动请求会被拒绝；核实后可能恢复执行符合条件的旧轮次回收，因此该工具标为具有删除风险。若提交响应丢失，先查询轮次状态。

`kubernetes_workspace_test_status` 接受 `directory` 和可选的 `runId`，省略时读取最近一轮。返回轮次 `id`、状态和当前可读的原生 Pod。能够确认唯一最终 Pod 时返回 `finalPod`。确认未启动时返回 `startupFailed` 和原因，停止状态暂无法确认时保留资源。`kubernetes_workspace_test_logs` 接受 `directory`、`runId` 及可选的 `podUid` 和 `container`，按需返回运行时仍可提供的原生日志。状态和日志查询会把已核实的轮次身份与状态同步到本机登记记录，目录中不标为只读。

顺序多完成 Job 的 `pods` 返回当前可核实归属的 Pod，日志须明确指定 `podUid`。本轮 Pod 会保留到下一轮实际运行并结束。自动回收整轮旧结果时，GCM 核对完整终止证据和对象归属，并保留 `keep` 轮次及证据不足的资源。

`kubernetes_workspace_test_cancel` 接受 `directory` 和当前 `runId`。原生挂起会让 Job 控制器终止活动 Pod。GCM 核实停止后才报告 `cancelled` 并处理本轮对象，上一轮结果继续保留。`keep` 保护停止后仍存在的 Job 和已结束的 Pod。查询保留轮次的默认日志时，GCM 须确认原 Job 是单完成且只记录了一个 Pod。其他情况请指定 `podUid`。

当前轮次回收通过 `cleanupState` 反馈，旧轮通过 `cleanup` 反馈，同轮重试 Pod 通过 `retryPodCleanup` 反馈。`accepted` 表示 GCM 已接受处理，底层删除请求可能尚未发出或完成。`deleting` 表示对象仍在删除，`gone` 表示原对象已不存在。遇到暂时的 API 失败时，GCM 保留已接受的回收进度。应用重启和只读查询不会触发回收，同工作区再次执行测试时可以继续。`nodeResourceState: unverified` 表示节点容器及磁盘状态尚未核实。资源列表将证据不足的终态 Pod 标为 `testRecordState: pendingIdentification`，这些对象继续保留。

### Agent 收尾

1. 启动时记录管理目录、目标 ID、命名空间及其 UID、测试轮次 ID，以及本次应用的 Deployment 和 Service。
2. 成功、失败或取消后，用 `kubernetes_workspace_test_status` 按轮次核对结果，用 `kubernetes_workspace_test_logs` 取得所需日志。用 `kubernetes_resource_list` 核对本次服务的状态。
3. 为后续联测保留所需服务。`Pending`（例如 `ErrImageNeverPull`）按当前工作负载未就绪报告。确实不再需要的测试服务，先确认 Deployment 归属、依赖和停止授权，再经项目的 Kubernetes 入口缩容。GCM MCP 当前没有专用停止工具，删除单个受控 Pod 后 Kubernetes 会重新创建。保留公共服务、持久卷和归属不明的资源。
4. 在任务结论中列出仍在运行、已保留、确认已回收和待处理的资源。对未能核实归属、状态或回收结果的资源注明名称和原因。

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

用 `project_cleanup_plan` 的 `path` 和 `mode: "history"` 只读检查留存容器。`confirmationRequired` 列出可单独确认的项，只读检查不会签发或替换审批令牌。省略 `mode` 沿用旧范围，显式取得 30 分钟有效的审批计划。将计划的 `planId`、同一 `path` 和非空、无重复的批准候选 ID 列表 `approved` 传给 `project_cleanup_execute`。执行前重查目录归属、退出状态、产物确认和引用，再按完整 ID 非强制删除满足条件的容器。

留存容器提交前保存回执。`deleted` 表示提交后已核实完整 ID 消失，`alreadyAbsent` 表示已确认原对象不存在，`pending` 表示仍在或无法核实。后两项仅在有对应结果时返回。卷、宿主挂载数据和未批准对象继续保留。

用 `project_cleanup_records` 传绝对 `path` 和可选 `planId` 查询回执，支持 `limit` / `offset`。记录包含时间、计划 ID、路径、资源名称与完整 ID、来源、状态和原因。`submitted` 和 `pending` 可附加当前观察 `present`、`absent` 或 `unavailable`。查询可在服务重启后使用，读取本身不会改变回执或重放删除。

用 `project_cleanup_recheck` 传绝对 `path` 和原 `planId`，可在重启后重新核对原失败和在途项。命中当前归属、身份与保护条件的原失败项进入 `candidates`。只有存在候选时才会返回新的 `planId` 和过期时间，需要通过 `project_cleanup_execute` 逐项重新批准。成功项、未批准项和新对象不会加入重查。

`records` 返回在途情况和无法继续的原失败项。`progress` 区分 `accepted`（已受理）、`deleting`（仍在删除）、`submissionUnverified`（提交未确认）、`alreadyAbsent`（原生 ID 已消失）、`drifted`（保护条件或身份变化）和 `unavailable`（无法读回）。在途项确认消失且登记身份仍匹配时，显式重查更新本地登记和回执，返回 `reconciliation: "settled"`。当前观察为消失、原登记无法核实时返回 `reconciliation: "deferred"`，保留原回执。该工具只查询引擎，适用的登记更新由 GCM 在本机完成。

### 启动盘点

可用桌面「管理目录」页的「启动盘点」或只读 `project_startup_inventory` 查询本次应用启动的盘点快照。MCP 接受 `limit` 和 `offset`，`status` 为 `notStarted`、`running`、`complete` 或 `partial`，每条记录包含 `kind`、适用的 `path`、身份及核对状态。`partial` 表示部分登记或原生对象无法核实。查询使用内存快照，手动重查仍使用 `project_cleanup_recheck`。

启动时检查已登记目录和已有在途记录。已提交的容器或镜像删除仅在原生对象和提交时的 Docker 引擎身份都能核实时结算本地登记和审计。引擎变化时报告 `engineChanged`，旧回执缺少引擎标识或当前引擎身份未知时报告 `engineIdentityUnverified`，原回执继续待核对。Kubernetes 仅观察已登记的在途 Job 和 Pod。B 级预授权不触发环境释放或恢复。旧镜像的构建链只提供历史候选线索，缺少可核实的换版接管与排空证据时保留。策略关闭时记录 `imageHistoryDisabled`，已提交的记录仍可读回。

### 目录清理策略

先用 `gcm_help` 发现 `project_cleanup_policy`，再用 `gcm_call` 传入现存管理目录的绝对 `path`。返回规范路径、`workspaceReleasePreauthorized`（当前 B 级预授权）、`longTermRetention` 和 `treePreauthorization`。有显式覆盖时返回 `workspacePreauthorization`，登记时取得的树授权仍有效时返回 `inheritedFrom`。查询不登记目录、不执行回收。能力缺失、连接失败或身份无法核实时报告未检查。

长期保留时跳过释放提醒，用户仍可主动暂停。释放须先解除长期保留。B 级预授权仍需要复核本次目录的独占、可重建和使用结束证据。历史回收、单项 `keep` 和持久数据授权各自适用原有规则。

`project_cleanup_policy_tighten` 接受同一 `path` 和 `action`。对有当前登记的目录，`disableWorkspacePreauthorization` 仅关闭本目录 B 级预授权，`enableLongTermRetention` 仅开启长期保留。桌面设置可授予 B 级预授权、管理树策略及解除长期保留。树授权只作用于启用后首次登记的规范子目录，撤销后重新启用只适用于随后登记的新目录。

### Agent 预授权收尾

Agent 明确结束独立任务后，先用 `gcm_help` 检查 `project_cleanup_plan` 和 `project_cleanup_execute` 的输入是否声明 `preauthorized`，并检查 `project_cleanup_records` 可用。工具缺失、连接失败或身份无法核实时报告「未检查」。继续工作、暂时保留和仅作检查时，只调用 `project_cleanup_plan`，传一个绝对 `path` 和 `mode: "workspace"`，省略 `prepareApproval`。这些调用不会写运行时资源或登记。

每个管理目录单独计划。调用 `gcm_call`，选择 `project_cleanup_plan` 并传 `{"path":"/absolute/worktree","mode":"workspace","prepareApproval":true,"preauthorized":true}`。响应的 `workspaceReleasePreauthorized` 表示本次确认的 B 级目录策略。只有 `preauthorized: true`、`executable: true`、`requiresApproval: false` 且存在 `planId` 时，才可提交其中选择的 `candidates`。`retained` 是保护或证据不足的对象，`unassociated` 是归属不明的 Kubernetes 对象，`unavailable` 是无法完整核查的部分。没有 `planId` 时报告保留原因。普通全选只选择返回的候选，取消的子项从列表中省略。

调用 `project_cleanup_execute` 时传 `{"path":"/absolute/worktree","planId":"<planId>","approved":["<candidate-id>"],"preauthorized":true}`。用计划返回的规范 `path`、一次性 `planId` 和非空且无重复的候选 ID。`approved` 只选择收尾对象，权限来自 GCM 校验的目录策略。取消全部时省略整个执行调用。普通执行、暂停、恢复和逐卷深度清理使用各自的计划。预授权计划不可混用，执行请求禁止携带 `confirmedVolume`。策略撤销、长期保留或执行前出现活动和依赖变更时，相关对象留在 `retained` 或 `skipped`，禁止自动升级到普通审批或 C 级清理。用户主动选择暂停或手动释放时，经原 `workspaceAction` 或普通 workspace 计划及逐项确认执行。安全历史仍按原有 A 级规则处理。

自动释放复用注册服务的本机 HTTP 排空探针 `io.ghost233.gcm.rollout.url`。GCM 只从登记配置和实际对象定位探针，使用 GET 读取 `workspaceRelease`。Docker 按完整 `containerId` 绑定。Kubernetes 按 `kubernetesUid`、`targetId`、`namespaceUid`、`kind` 绑定。探针须基于服务自身掌握的任务完成及全部使用者信息，同时确认 `exclusive: true`、`taskEnded: true`、`rebuildable: true`、`admissionClosed: true` 和 `inFlight: 0`。它必须维持关闭状态直到释放或由独立流程显式恢复。无可核实重建配置、同目录仍有使用者、受保护的暂停环境、联测绑定以及证据不完整的对象均保留。自动收尾不会向探针提交排空请求，任务声明或客户端字段也不充当运行时证据。

执行后用 `project_cleanup_records` 传回同一 `path` 和 `planId`，按 `hasMore`/`nextOffset` 读完整页。预授权尝试的审计 `source` 为 `preauthorized`。`deleted` 或 `alreadyAbsent` 表示已读回原生对象不存在，`skipped` 表示保护生效。执行的 `pending` 或审计的 `submitted`、`pending` 需继续核对。读到 `observation: "absent"` 时可显式调用 `project_cleanup_recheck`，以同一 `path` 和原 `planId` 获取 `reconciliation: "settled"`。未核实提交结果时按原计划读回，避免重复执行。业务任务结果、资源收尾状态和待核对对象分别报告。

镜像 `keep` 按运行时镜像 ID 生效，覆盖该内容的全部标签、摘要引用与 ID。显式 `project` 可登记没有目录配置的项目，省略 `keep` 沿用原值。用 `project_resource_release_keep` 按记录 ID 解除保留。具体删除入口及返回字段见 [项目工作流](project-workflow.md#镜像保留)。

依赖镜像与缓存按输入复用，SDK 提前准备，最终组装和启动时不安装 SDK；临时测试数据留在容器内，先取回结果再清理。

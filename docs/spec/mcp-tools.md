# MCP 工具契约

Ghost Container Manager（GCM）内嵌 MCP server，与桌面 UI 共用同一服务层。MCP 协议面只注册 3 个入口工具（`gcm_help`、`gcm_query`、`gcm_call`），共暴露 124 个业务工具，覆盖 9 个领域。

业务工具的名称、域、描述、schema、风险注解与示例的唯一来源是 `lib/mcp/tool_catalog.dart`（按域拆分在 `lib/mcp/catalog/*.dart`）。各域处理函数由同一注册表绑定，分发前统一校验参数。

## 入口与目录发现

### 3 个入口工具

| 工具 | readOnly | destructive | idempotent | 关键参数与说明 |
| --- | --- | --- | --- | --- |
| `gcm_help` | `true` | `false` | `true` | `domain`, `query`, `tool`, `tools`。发现业务工具目录、按域或关键字过滤、读取完整 schema 与示例。 |
| `gcm_query` | `true` | `false` | `true` | `tool*`, `arguments`。增量只读入口。服务端强制校验目标工具 `readOnlyHint == true`；非只读工具及携带 `includeSecretData: true` 的 `kubernetes_resource_get` 均返回 `INVALID_ARGUMENT` 并提示改用 `gcm_call`，处理函数不执行。 |
| `gcm_call` | `false` | `true` | `false` | `tool*`, `arguments`。通用调用入口，可调用全部 124 个业务工具（对只读工具保持向后兼容）。外层保守标记 `destructiveHint: true`（见 [ADR-0003](../adr/0003-conservative-gcm-call-annotation.md)）。 |

### `gcm_help` 模式与 `catalogRevision`

- **总目录**：不传参数，返回当前已挂载的全部业务工具，按 9 个域分组，包含名称、标题、描述、必填参数列表与注解。
- **按域过滤**：传 `domain`（合法值：`system`、`container`、`image`、`mount`、`network`、`compose`、`project`、`registry`、`kubernetes`）。未知域返回 `INVALID_ARGUMENT` 与合法域清单。
- **关键字搜索**：传 `query`，对 `name`、`title`、`domain`、`description` 做不区分大小写的子串匹配；可与 `domain` 组合使用。
- **单工具定义**：传 `tool`，返回 `{mode: "tool", catalogRevision, tool: {...}}`，包含完整 `inputSchema`、`outputSchema`、五字段注解、`meta` 与 `example`。未知工具返回 `NOT_FOUND` 并附相近工具建议及完整清单。
- **批量定义**：传 `tools`（1 到 10 个工具名数组），返回 `{mode: "tools", catalogRevision, tools: [...]}`。
- **互斥规则**：`tool` 与 `domain`/`tools`/`query` 互斥；`tools` 与 `domain`/`tool`/`query` 互斥。同传返回 `INVALID_ARGUMENT`。
- **`catalogRevision`**：所有模式响应均携带注册表规范化 JSON（键递归排序、无空白）的 SHA-256 前 12 位小写 hex。目录不变则哈希不变，客户端可按此缓存并在变化后重新获取。

### 参数校验与只读约束

`gcm_query` 与 `gcm_call` 在调用处理函数前，均使用 `mcp_dart` 内建 JSON Schema 校验器（draft 2020-12）按注册表 `inputSchema` 校验 `arguments`（默认 `additionalProperties: false`）。校验失败返回 `isError: true` 与 `INVALID_ARGUMENT`（附缺失字段、未知字段及示例提示），处理函数不执行。

调用方应优先通过 `gcm_query` 调用 `readOnlyHint: true` 的工具，避免触发宿主的破坏性审批提示。业务层不引入 Session ID、Goal ID、task GUID 或心跳租约；HTTP 层的 `mcp-session-id` 仅用于 MCP 传输会话。

## 传输、发现与安全

### Streamable HTTP 与 `mcp-endpoint.json`

- **Streamable HTTP 端点**：随应用启停（默认开启），监听 `http://127.0.0.1:35731/mcp`（端口可在设置中修改）。
- **端点发现文件**：服务端启动后原子写入 `~/Library/Application Support/com.ghost233.ghostcontainermanager/mcp-endpoint.json`，内容包含 `url`、`port`、`pid` 与 `version`。停止或退出时仅当文件中的 `pid` 与当前进程一致才删除该文件。
- **stdio 瘦代理**：`lib/mcp/stdio_proxy.dart` 在 stdin/stdout 与 Streamable HTTP 端点之间转发换行分隔的 JSON-RPC，支持 `mcp-session-id` 透传、SSE 事件解包、并发请求与 EOF 时发送 `DELETE` 关闭会话。端点解析优先级：
  1. CLI `--port N`
  2. CLI `--endpoint-file PATH`（未传时若默认 `mcp-endpoint.json` 存在则读取）
  3. 环境变量 `GCM_MCP_PORT`
  4. 默认值 `http://127.0.0.1:35731/mcp`

### HTTP 安全边界与限额

- **`Origin` 校验**：默认 `allowedOrigins` 为空集合。携带**任意** `Origin` 头的 HTTP 请求都会被直接拒绝并返回 `403`（`Forbidden: origin not allowed`），不做任意回环 `Origin` 反射；未在白名单内的请求响应会剥离 `access-control-*` 头。
- **`Host` 校验（DNS 重绑定防护）**：仅允许 `127.0.0.1`、`localhost`、`[::1]` 或当前绑定的 `host`（可带端口）；缺失、未加方括号的 `::1` 或其他 `Host` 返回 `403`（注：受 `dart:io` `HttpServer` 解析实现限制，重复 `Host` 头按最后一个生效）。
- **请求体与会话限额**：`POST`/`PUT` 请求体默认上限 4 MiB（超限返回 `413`）；请求体读取超时默认 30 秒（超时返回 `408`）；并发 HTTP 会话默认上限 64（超出按 LRU 淘汰），空闲 TTL 默认 30 分钟。
- **Secret 脱敏**：`kubernetes_resource_get` 读取 `Secret` 时，默认将 `data` 与 `stringData` 脱敏为 `[REDACTED]`，并移除 `kubectl.kubernetes.io/last-applied-configuration` 注解；`includeSecretData: true` 必须经 `gcm_call` 调用（`gcm_query` 会返回 `INVALID_ARGUMENT` 拒绝），且禁止用于系统命名空间（`kube-system`、`kube-public`、`kube-node-lease`）。
- **错误与结构化输出**：协议错误留在 JSON-RPC；业务失败返回 `isError: true`，同时在 `content`（JSON 文本）和 `structuredContent` 中给出结构化错误（`code`、`message`、`hint`、`source`）。

### 分页契约

支持 `limit` / `offset` 的列表工具遵循 [ADR-0004](../adr/0004-list-pagination-contract.md)：`limit` 默认 50、上限 500（超出 `[1, 500]` 返回 `INVALID_ARGUMENT`），`offset` 默认 0；响应携带 `total`、`returned`、`hasMore`、`nextOffset`（末页为 `null`）。

## 业务工具目录（共 124 个）

下表按 `kToolCatalog` 声明顺序统计 9 个域的工具数量：

| 领域 | 数量 | 说明 |
| --- | ---: | --- |
| system | 8 | Docker 端点状态、引擎信息、context 列表、磁盘占用与系统清理 |
| container | 18 | 容器全生命周期、日志、统计、exec、文件复制、进程与文件系统差异 |
| image | 14 | 镜像列表、构建、推送、拉取、标签、层历史、归档校验、清理与删除审计 |
| mount | 7 | 跨容器挂载聚合与 Docker 命名卷管理（含保护检查） |
| network | 7 | Docker 网络管理与容器接入/断开（保护内建网络） |
| compose | 18 | 标准 Docker Compose 校验、编排、一次性任务、事件与后台任务队列 |
| project | 26 | 项目工作流、管理目录登记/注销、资源保护查询、A/B/C 清理与审计 |
| registry | 3 | 本机 127.0.0.1 镜像仓库状态与启停 |
| kubernetes | 23 | 已核实本机回环 Kubernetes 集群查询、工作区服务/测试、联测与运维 |
| **合计** | **124** | — |

各域工具表中，参数后带 `*` 表示必填；`readOnly` 为 `true` 的工具可直接通过 `gcm_query` 调用。

### system（8）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `system_status` | `true` | `false` | 无参数。返回连接状态、CLI 与 Engine 版本、资源计数，以及 `engineId`、当前 `context`、Compose 插件探测/`composeVersion` 与扩展引擎信息（`os`、`architecture`、`ncpu`、`memTotal`、`driver`）；扩展探测失败时自动省略。 |
| `system_start` | `false` | `false` | 无参数。检查当前 Docker 端点是否已连接；不执行品牌专用启动命令。 |
| `system_stop` | `false` | `true` | 无参数。Docker 兼容接口无通用停止命令，返回明确不支持错误。 |
| `system_df` | `true` | `false` | `verbose`。读取 `docker system df` 磁盘摘要与分项明细（`images`、`containers`、`volumes`、`buildCache` 与 `reclaimableBytes`），保留 `available`/`totalBytes`/`imagesBytes`/`volumesBytes` 兼容字段；`verbose=true` 透传原始 `--verbose` JSON。 |
| `system_info` | `true` | `false` | 无参数。返回当前活动 Docker context、Compose 插件版本与解析后的 `docker info` 详情（OS、架构、CPU、内存、存储驱动、计数）。 |
| `system_context_list` | `true` | `false` | `limit`, `offset`。列出已配置 Docker contexts（名称、是否激活、描述、端点），按 `name` 升序分页。 |
| `system_prune` | `false` | `true` | `all`, `volumes`, `filters`。执行 `docker system prune --force`；`all` 与 `volumes` 默认 `false`。`volumes=true` 永久删除未用匿名卷，`all=true` 删除所有未引用镜像。 |
| `system_builder_prune` | `false` | `true` | `all`, `filters`。执行 `docker builder prune --force`；`all` 默认 `false`（仅悬空构建缓存），`true` 清理全部未用构建缓存。 |

### container（18）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `container_list` | `true` | `false` | `all`, `label`, `status`, `limit`, `offset`。列出容器（含 `id`、`dockerId`、镜像、状态、健康状态、端口、标签、网络）；`label` 为精确 `key=value`；按 `id` 升序分页。 |
| `container_inspect` | `true` | `false` | `id*`。返回单个容器完整详情（状态、镜像、标签、网络、入口命令、环境变量、端口映射、停止信号与原始 `configuration`）。 |
| `container_logs` | `true` | `false` | `id*`, `tail`, `since`。一次性读取日志（`tail` 默认 100），保留原始时间戳；`stdout`/`stderr` 各最多 64 KiB，超限标 `truncated`。 |
| `container_stats` | `true` | `false` | `id*`。返回运行中容器一次性资源快照（内存、CPU 百分比、网络、块设备、进程数）；未运行返回 `CONFLICT`。 |
| `container_create` | `false` | `false` | `name`, `image*`, `command`, `env`, `ports`, `network`, `mounts`, `labels`, `start`。从本地镜像创建容器（默认不启动、不自动拉取）。`ports` 支持对象或 `[hostIp:]host:container[/tcp\|udp]`（如 `127.0.0.1:8080:80`、`[::1]:8080:80`）；`mounts` 支持 `bind`（默认）、`volume`、`tmpfs`。 |
| `container_start` | `false` | `false` | `id*`, `dockerId`。启动容器（已运行幂等成功）；可选 `dockerId` 防同名重建。 |
| `container_stop` | `false` | `false` | `id*`, `dockerId`, `timeoutSeconds`。优雅停止容器（默认等待 5 秒，超时由 runtime 发 SIGKILL）。 |
| `container_restart` | `false` | `false` | `id*`, `dockerId`, `timeoutSeconds`。按 stop 后 start 合成重启（非原子）。 |
| `container_kill` | `false` | `true` | `id*`, `signal`。向容器主进程发信号；`signal` 默认 `KILL`，兼容 `SIG` 前缀。 |
| `container_delete` | `false` | `true` | `id*`, `dockerId`, `force`。删除容器；运行中须 `force=true`，`stopping` 返回 `CONFLICT`，不存在按幂等成功处理。 |
| `container_exec` | `false` | `false` | `id*`, `command*`, `timeoutSeconds`, `workdir`, `user`, `env`。在运行中容器执行一次性非 TTY 命令（argv 数组，不经 shell）；`timeoutSeconds` 默认 60、上限 600；两路输出各最多 64 KiB。 |
| `container_pause` | `false` | `false` | `id*`, `dockerId`。暂停运行中容器内全部进程。 |
| `container_unpause` | `false` | `false` | `id*`, `dockerId`。恢复已暂停容器内全部进程。 |
| `container_rename` | `false` | `false` | `id*`, `newName*`, `dockerId`。重命名容器；`newName` 须与现名不同且符合 Docker 命名规则。 |
| `container_cp` | `false` | `true` | `id*`, `direction*`, `containerPath*`, `hostPath*`, `archive`, `followLink`, `dockerId`。容器与宿主机间复制文件/目录（`direction`: `from`/`to`，`hostPath` 须为绝对路径）；可能覆盖目标文件。 |
| `container_prune` | `false` | `true` | `labelFilter`。删除已停止容器（`docker container prune --force`），可选 `key` 或 `key=value` 过滤。 |
| `container_top` | `true` | `false` | `id*`, `psArgs`。读取运行中容器内进程表（表头与行字段）。 |
| `container_diff` | `true` | `false` | `id*`。读取容器可写层相对基础镜像的变更（added/A、modified/C、deleted/D）。 |

### image（14）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `image_list` | `true` | `false` | `limit`, `offset`。列出全部镜像（含悬空镜像 `tag: null`、`dangling: true`），按 `reference` 升序分页。 |
| `image_inspect` | `true` | `false` | `reference*`。返回镜像配置摘要（环境变量、入口命令、暴露端口、标签、层数、平台、大小）与原始 `raw` JSON。 |
| `image_delete` | `false` | `true` | `reference*`。移除镜像或 tag；执行前按镜像 ID 重查跨项目 `keep` 保留记录，受保护返回 `CONFLICT`；响应附 `auditStatus`。 |
| `image_delete_audit` | `true` | `false` | `since`, `until`, `project`, `reference`, `imageId`, `result`, `limit`, `offset`。旧版兼容入口，查询最近 7 天镜像删除/保留/失败审计（按时间倒序分页）；扩展筛选请用 `image_deletion_audit`。 |
| `image_pull` | `false` | `false` | `reference*`, `platform`。拉取镜像（长任务，约 10 Hz 折叠上报 progress notification）。 |
| `image_save` | `false` | `false` | `reference*`, `path*`。导出镜像为 GCM 本机绝对路径 `.tar`（不覆盖已有文件），返回 `context`、`bytes`、`sha256`。 |
| `image_load` | `false` | `true` | `path*`, `expectedSha256*`, `confirmTagChanges*`。对临时副本重校验 SHA-256 后导入 `.tar`；不启动容器，可能覆盖同名 tag。 |
| `image_archive_checksum` | `true` | `false` | `path*`。计算 GCM 本机现有非空普通 `.tar` 文件的 64 位小写 SHA-256（拒绝符号链接），供 `image_load` 使用。 |
| `image_build` | `false` | `false` | `contextDir*`, `dockerfile`, `tag`, `buildArgs`, `target`, `noCache`, `platform`, `timeoutSeconds`。独立执行 `docker build`（不依赖 `ghostcontainer.toml`）；`contextDir` 须为绝对路径，超长输出保留尾部并标 `truncated`。 |
| `image_tag` | `false` | `false` | `source*`, `target*`。创建或更新目标 tag；`target` 不可为摘要或原始镜像 ID，省略 tag 默认 `:latest`。 |
| `image_push` | `false` | `false` | `reference*`, `timeoutSeconds`。推送本地镜像到远端或本地仓库；超长输出保留尾部并标 `truncated`。 |
| `image_history` | `true` | `false` | `reference*`。返回镜像各层构建历史（层 ID、创建时间、构建指令、大小、标签）。 |
| `image_prune` | `false` | `true` | `all`, `filters`。执行 `docker image prune --force`（默认 `all=false` 仅悬空镜像）；任一候选受 `keep` 保护时拒绝并返回 `CONFLICT`（`error.details.reason="keep"`）。 |
| `image_deletion_audit` | `true` | `false` | `since`, `until`, `project`, `reference`, `imageId`, `result`, `source`, `includeEngineId`, `limit`, `offset`。扩展版镜像删除审计查询，在 `image_delete_audit` 基础上新增 `source` 来源筛选与 `includeEngineId` 开关。 |

### mount（7）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `mount_list` | `true` | `false` | `limit`, `offset`。聚合所有容器（含已停止）的挂载配置（`bind`/`volume`/`tmpfs`），按 `name` 升序分页。 |
| `mount_inspect` | `true` | `false` | `name*`。查看单个挂载详情（按 `mount_list` 返回的 `name`，如宿主路径或 `tmpfs:<目标路径>`）。 |
| `mount_volume_list` | `true` | `false` | `limit`, `offset`。列出当前引擎全部命名卷（含未挂载/孤立卷）及容器引用、`driver`、`nativeId`，按 `name` 升序分页。 |
| `mount_volume_create` | `false` | `false` | `name*`, `driver`, `labels`, `opts`。创建 Docker 命名卷并返回完整元数据。 |
| `mount_volume_inspect` | `true` | `false` | `name*`。查看单个 Docker 命名卷完整元数据（驱动、挂载点、标签、选项、`nativeId`、使用容器）。 |
| `mount_volume_delete` | `false` | `true` | `name*`, `force`。删除单个命名卷（`docker volume rm`）。删除前检查容器引用、内置角色标签及项目/Kubernetes 保护记录（`builtin`/`inUse`/`retained`），受保护或正在使用时阻止。 |
| `mount_volume_prune` | `false` | `true` | `all`, `filters`。清理未用卷（默认 `all=false` 仅匿名卷，`true` 含未用命名卷）。若存在受 `retained`/`builtin` 保护的未用卷，拒绝批量清理并返回 `CONFLICT`。 |

### network（7）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `network_list` | `true` | `false` | `limit`, `offset`。列出所有网络（名称、子网、模式、是否内建、接入容器数），按 `id` 升序分页。 |
| `network_get` | `true` | `false` | `id*`。查看单个网络详情与接入容器（`id`、IP、hostname）。 |
| `network_create` | `false` | `false` | `name*`, `driver`, `subnet`, `gateway`, `internal`, `labels`。创建用户自定义网络；禁止使用 `bridge`/`host`/`none`，指定 `gateway` 时须同时提供 `subnet`。 |
| `network_delete` | `false` | `true` | `id*`, `expectedNativeId`。删除用户自定义网络；始终阻止删除内建网络（`bridge`/`host`/`none`，含按 64 位 `nativeId` 寻址）；可选 `expectedNativeId` 防同名重建。 |
| `network_connect` | `false` | `false` | `network*`, `container*`, `aliases`。将容器接入指定网络，可选附加 DNS 别名。 |
| `network_disconnect` | `false` | `false` | `network*`, `container*`, `force`。将容器从指定网络断开。 |
| `network_prune` | `false` | `true` | `filters`。清理所有未被容器使用的用户自定义网络。 |

### compose（18）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `compose_list` | `true` | `false` | `limit`, `offset`, `path`, `projectName`, `service`。按容器 label 聚合 Compose 项目及容器状态、Docker `health`，按 `name` 升序分页。 |
| `compose_events` | `true` | `false` | `limit`, `offset`, `path`, `projectName`, `service`, `containerId`, `since`。读取引擎保留的 `create`/`start`/`die`/`oom` 事件，按 Docker 返回顺序分页。 |
| `compose_config` | `true` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `mode`, `summary`。只读校验本地 Compose 配置；默认 `mode: "static"`（仅 `file`，可用 `summary`），`mode: "effective"` 用原生 Compose 合并与插值。 |
| `compose_up` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path`, `services`, `noDeps`, `wait`, `build`, `noBuild`, `dryRun`, `forceRecreate`, `protectRollout`, `pull`。运行标准 Compose `up --detach`；指定 `path` 时核对并登记新建容器。 |
| `compose_run` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path*`, `service*`, `command`, `entrypoint`, `stdin`, `volumes`, `noDeps`, `background`, `rm`。非 TTY 运行一次性任务；默认回收任务容器，`rm: false` 留存并登记，`background: true` 返回 `taskId`。 |
| `compose_task_status` | `true` | `false` | `taskId*`。查询当前 GCM 实例内后台 `compose_run` 任务状态；终态含退出码与两路输出。 |
| `compose_task_wait` | `true` | `false` | `taskId*`。等待后台任务退出并保存两路输出，返回退出码与回收结果。 |
| `compose_task_cancel` | `false` | `false` | `taskId*`。核实任务容器身份后按完整 ID 停止，返回核实后的退出结果与 `stopStatus`。 |
| `compose_exec` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path*`, `service*`, `index`, `command*`。在指定服务副本中非交互执行命令；两路输出各最多 64 KiB。 |
| `compose_logs` | `true` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path*`, `service*`, `index`, `tail`, `since`。一次性读取服务日志（`tail` 默认 100），两路输出各最多 64 KiB。 |
| `compose_stop` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path*`, `service*`。停止指定服务容器并保留容器。 |
| `compose_down` | `false` | `true` | `file`, `path`, `projectName`, `removeOrphans`, `removeVolumes`。停止并移除项目容器与网络（`file` 与 `projectName` 至少一项；指定 `path` 时须提供 `file` 以核对管理目录并加锁）。`removeVolumes: true`（默认 `false`）**必须同时提供 `file`**，会永久删除声明的命名卷及关联匿名卷。 |
| `compose_detect` | `true` | `false` | 无参数。探测是否已安装可用的 Docker Compose 插件并返回摘要。 |
| `compose_build` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path`, `services`, `noCache`, `pull`, `buildArgs`, `timeoutSeconds`。构建或重建 Compose 服务镜像（须提供 `file` 或 `files`）。 |
| `compose_pull` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path`, `services`, `ignorePullFailures`, `policy`, `timeoutSeconds`。拉取服务镜像（须提供 `file` 或 `files`；`policy`: `missing`/`always`）。 |
| `compose_restart` | `false` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path`, `services`, `timeoutSeconds`, `noDeps`。重启服务容器（须提供 `file` 或 `files`，非幂等）。 |
| `compose_ps` | `true` | `false` | `file`, `files`, `envFiles`, `profiles`, `projectName`, `path`, `services`, `all`, `limit`, `offset`。列出 Compose 服务容器状态（须提供 `file` 或 `files`），支持分页。 |
| `compose_task_list` | `true` | `false` | `project`, `includeCompleted`, `limit`, `offset`。列出当前 GCM 实例内存中的后台 `compose_run` 任务（不调用 Docker CLI），按最新提交倒序分页。 |

### project（26）

注意：`directory_list`、`directory_register`、`directory_unregister` 与 `resource_protection_list` 虽然不以 `project_` 开头，但在注册表中归属 `project` 域。

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `project_list` | `true` | `false` | `limit`, `offset`。列出由容器 label 与 `ghostcontainer.toml` 发现的项目，按 `project` 升序分页。 |
| `project_get` | `true` | `false` | `project`, `path`（二选一）。返回项目镜像、容器、使用状态与持久化 `resources`。 |
| `project_init` | `false` | `false` | `path*`, `prefix`。在目录创建仅含 `prefix` 的 `ghostcontainer.toml`。 |
| `project_build` | `false` | `false` | `project`, `path`, `name*`, `dockerfile`, `context`, `buildArgs`, `skipTests`, `noCache`。构建 `{prefix}-{name}:latest`（MCP 默认跳过测试）并登记镜像身份；失败返回末 50 行与持久日志路径。 |
| `project_test` | `false` | `false` | `project`, `path`, `name*`, `command*`。运行一次性测试容器；非零退出作为结果数据返回。 |
| `project_reclaim` | `false` | `true` | `project`, `path`, `dryRun`, `force`, `approvedImages`。停删项目容器并释放无引用镜像；执行前重查归属、引用与跨项目 `keep`。 |
| `project_publish` | `false` | `true` | `project`, `path`, `name*`, `deleteLocal`, `expectedImageId`。推送镜像到本机 `127.0.0.1:5056` registry，可选删除本地 tag（受 `keep` 保护）。 |
| `project_restore` | `false` | `false` | `project`, `path`, `name*`。从本机 registry 拉回并恢复项目镜像 tag。 |
| `project_resource_record` | `false` | `false` | `project`, `path`, `kind*`, `reference*`, `purpose*`, `taskId`, `dependsOn`, `supersedes`, `temporary`, `resultsCollected`, `keep`。登记或更新资源元数据与留存容器产物收集状态；省略 `keep` 沿用原值。 |
| `project_cleanup_policy` | `true` | `false` | `path*`。读取目录的 A 级历史回收、B 级预授权、长期保留与树授权状态；不登记目录、不执行回收。 |
| `project_cleanup_policy_tighten` | `false` | `false` | `path*`, `action*`。收紧目录策略：`disableImageHistory`、`disableWorkspacePreauthorization` 或 `enableLongTermRetention`。放宽操作须在桌面完成。 |
| `project_cleanup_plan` | `false` | `false` | `project`, `path`, `mode`, `prepareApproval`, `preauthorized`, `workspaceAction`。生成清理预览或 30 分钟审批计划。显式 `mode`（`history`/`workspace`/`deep`）默认只读；签发 B/C 审批计划须传 `prepareApproval: true`。纯只读预览优先用 `project_cleanup_preview`。 |
| `project_resource_release_keep` | `false` | `false` | `project`, `path`, `recordId*`。按资源记录 ID 解除单条镜像保留（不删除资源）。 |
| `project_cleanup_execute` | `false` | `true` | `project`, `path`, `planId*`, `approved*`, `preauthorized`, `confirmedVolume`。一次性消费计划并执行获批 ID；执行前重查归属、身份、状态与引用。`deep` 模式须传与唯一 `approved` 一致的 `confirmedVolume`。 |
| `project_cleanup_history_batch_plan` | `false` | `false` | `paths*`。为明确选定的多个已登记目录预览 A 级留存容器候选并生成各自 30 分钟计划（不支持 B/C 级）。 |
| `project_cleanup_history_batch_execute` | `false` | `true` | `approvals*`。一次确认多个目录的 A 级候选子集并逐目录提交（拒绝 B/C 与旧计划）。 |
| `project_startup_inventory` | `true` | `false` | `limit`, `offset`。读取本次应用启动后的内存盘点快照（不触发盘点或资源操作）。 |
| `project_cleanup_records` | `true` | `false` | `path*`, `planId`, `limit`, `offset`。按目录读取回收回执；待核对项附当前原生观察，不重放删除。 |
| `project_cleanup_recheck` | `false` | `false` | `path*`, `planId*`。重启后核对原失败与在途项，不向引擎提交删除；在途确认消失时结算本地登记与回执，原失败安全项签发新 `planId`。 |
| `project_cleanup_preview` | `true` | `false` | `path*`, `mode*`。专用只读目录回收预览（`history`/`workspace`/`deep`），不签发审批计划、不登记资源，可直接经 `gcm_query` 调用。 |
| `directory_list` | `true` | `false` | `limit`, `offset`。列出已登记管理目录及状态（`available`/`missing`/`identityUnverified`/`identityChanged`），按 `path` 升序分页。 |
| `directory_register` | `false` | `false` | `path*`。显式登记已存在的绝对路径为管理目录，返回规范路径。纯元数据操作，不修改磁盘文件，也不创建或认领既有/未关联资源。 |
| `directory_unregister` | `false` | `true` | `path*`, `forceUnverifiedLegacy`。取消登记指定管理目录（允许目录已在磁盘缺失）。纯元数据操作，绝不删除磁盘文件或 Docker/Kubernetes 对象，但会清除保护与归属元数据；存在进行中回收、Compose/Kubernetes 忙锁、活跃测试轮次或未完成意图时阻止；`forceUnverifiedLegacy: true` 仅清除缺少目录身份记录的旧版（`v1.1.9`）未完成创建意图（已核实意图仍阻止）；未登记返回 `removed=false`。 |
| `resource_protection_list` | `true` | `false` | `kind*`, `limit`, `offset`。只读查询 `image`、`volume` 或 `network` 的保护分组、归属目录、引用与保护原因，按 `identity` 升序分页。 |
| `project_image_history` | `true` | `false` | `path*`, `limit`, `offset`。查询目录的自动历史镜像回收审计记录（当前后端最多返回最近 50 条），支持分页。 |
| `project_build_logs` | `true` | `false` | `project*`, `name*`。读取指定项目与镜像名最近一次持久化的构建失败日志（无记录时 `found: false`）。 |

### registry（3）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `registry_status` | `true` | `false` | 无参数。读取本地 registry 容器、HTTP 健康、端口与数据目录占用。 |
| `registry_start` | `false` | `false` | `port`。幂等启动 `127.0.0.1` 本地 registry（首次拉取并创建容器，保留已有数据）。 |
| `registry_stop` | `false` | `true` | 无参数。停止本地 registry 容器，不删除容器或持久化数据。 |

### kubernetes（23）

| 工具 | readOnly | destructive | 关键参数与说明 |
| --- | --- | --- | --- |
| `kubernetes_namespace_list` | `true` | `false` | `limit`, `offset`。列出已核实本机集群的命名空间及归属（系统、`workspace`、`public`、`unassociated`），分页返回。 |
| `kubernetes_namespace_register_public` | `false` | `false` | `targetId*`, `namespace*`, `namespaceUid*`。登记现有未关联命名空间为公共区，仅写 GCM 本机记录；同步匹配联测成员分类。 |
| `kubernetes_namespace_unregister_public` | `false` | `true` | `targetId*`, `namespace*`, `namespaceUid*`, `stale`。解除公共区登记及保护（不改集群对象）；原目标永久失效时方可传 `stale: true`。 |
| `kubernetes_resource_list` | `true` | `false` | `namespace*`, `targetId`, `namespaceUid`, `limit`, `offset`。分页列出命名空间资源（13 种支持 Kind）与原生 `ownerReferences`，按类型与名称排序。 |
| `kubernetes_workspace_services_start` | `false` | `false` | `directory*`, `files*`, `targetId`, `namespaceUid`。创建或复用工作区命名空间并应用原生 `apps/v1` Deployment 与 `v1` Service 清单；支持固定 Preview 换版注解。 |
| `kubernetes_joint_test_bind` | `false` | `false` | `group*`, `targetId*`, `service*`, `directory`, `manifest`, `namespace`, `namespaceUid`。将工作区 Service 或共享依赖绑定到本地联测组。 |
| `kubernetes_joint_test_list` | `true` | `false` | `limit`, `offset`。按名称分页列出本地保存的联测组。 |
| `kubernetes_joint_test_status` | `true` | `false` | `group*`。读取联测组成员实时状态（`waiting`/`ready`）与 EndpointSlice 就绪原因。 |
| `kubernetes_workspace_test_start` | `false` | `true` | `directory*`, `file*`, `keep`, `targetId`, `namespaceUid`。提交原生 `batch/v1` Job；核实上轮后可能回收符合条件的旧测试 Job 和 Pod。 |
| `kubernetes_workspace_test_status` | `false` | `false` | `directory*`, `runId`。读取工作区测试轮次状态与 Pod（省略 `runId` 查最近一轮），并同步本机轮次记录（因此 `readOnly: false`）。 |
| `kubernetes_workspace_test_cancel` | `false` | `true` | `directory*`, `runId*`。请求停止指定测试轮次；核实停止后报告 `cancelled` 并处理本轮对象，保留上一轮结果。 |
| `kubernetes_workspace_test_logs` | `false` | `false` | `directory*`, `runId*`, `podUid`, `container`。读取测试 Pod 原生日志（最多 1000 行、256 KiB），读取前同步本机轮次记录（因此 `readOnly: false`）。 |
| `kubernetes_pod_logs` | `true` | `false` | `namespace*`, `pod*`, `container`, `tailLines`, `sinceSeconds`, `previous`, `timestamps`, `targetId`, `namespaceUid`。只读读取任意 Pod/容器日志，不修改本机测试轮次记录。 |
| `kubernetes_event_list` | `true` | `false` | `namespace*`, `involvedObjectName`, `involvedObjectKind`, `targetId`, `namespaceUid`, `limit`, `offset`。只读列出命名空间 Events，支持对象过滤与分页。 |
| `kubernetes_resource_get` | `true` | `false` | `kind*`, `namespace*`, `name*`, `includeSecretData`, `targetId`, `namespaceUid`。只读读取单个资源原始 JSON（含 `uid`、`resourceVersion`）。`Secret` 默认脱敏 `data`/`stringData` 为 `[REDACTED]` 并移除 `last-applied-configuration`；`includeSecretData: true` 须经 `gcm_call` 调用（`gcm_query` 拒绝）且禁止用于系统命名空间。 |
| `kubernetes_workload_scale` | `false` | `false` | `kind*`, `namespace*`, `name*`, `replicas*`, `uid*`, `resourceVersion*`, `targetId`, `namespaceUid`。按 `uid` 与 `resourceVersion` 前置条件扩缩容 `Deployment` 或 `StatefulSet`（`replicas >= 0`）；拒绝系统命名空间。 |
| `kubernetes_workload_restart` | `false` | `false` | `kind*`, `namespace*`, `name*`, `uid*`, `resourceVersion*`, `targetId`, `namespaceUid`。按前置条件触发 `Deployment`/`StatefulSet`/`DaemonSet` 滚动重启；拒绝系统命名空间。 |
| `kubernetes_resource_delete` | `false` | `true` | `kind*`, `namespace*`, `name*`, `uid*`, `resourceVersion*`, `propagationPolicy`, `targetId`, `namespaceUid`。按前置条件删除单个资源（默认 `Background`）；拒绝系统命名空间。 |
| `kubernetes_terminal_pods_cleanup` | `false` | `true` | `namespace*`, `dryRun`, `approvedUids`, `targetId`, `namespaceUid`。预览或按 `approvedUids` 删除终态 Pod（`Succeeded`/`Failed`/`Evicted`），默认 `dryRun: true`；跳过终止中与受保护/活动测试轮次 Pod，拒绝系统命名空间。 |
| `kubernetes_joint_test_unbind` | `false` | `true` | `group*`, `directory*`。从本地联测组解除目录绑定；空组一并移除，不删除集群资源。 |
| `kubernetes_joint_test_delete` | `false` | `true` | `group*`。删除本地保存的联测组记录，不删除集群资源。 |
| `kubernetes_workspace_test_abandon` | `false` | `true` | `directory*`, `runId*`, `forceStale`。将卡住/失联的活动测试轮次在本地标为已结束（不删集群对象）；默认核验目标一致且 Job 已不存在。 |
| `kubernetes_namespace_unregister_stale` | `false` | `true` | `directory*`, `targetId`, `namespaceUid`, `verifyCluster`。注销工作区在本地登记的失效命名空间记录（不删集群对象）；默认 `verifyCluster: true`。 |

## Docker 与 Compose 行为

容器、镜像、网络、构建和编排使用标准 Docker CLI，沿用现有 context 和端点。Compose 使用标准 Docker Compose，项目与服务标签为 `com.docker.compose.project`、`com.docker.compose.service`。项目维护 Compose 文件固定运行参数；直接入口的实际参数须一致。校验 Compose 配置请统一调用 `compose_config`。

`system_status` 返回真实连接状态、CLI 与 Engine 版本、资源计数，以及 `engineId`、当前 `context`、Compose 插件探测/`composeVersion` 与扩展引擎信息（`os`、`architecture`、`ncpu`、`memTotal`、`driver`）；扩展探测失败时自动省略。`system_df` 返回 `images`、`containers`、`volumes`、`buildCache` 分类明细与 `reclaimableBytes`，同时保留 `available`/`totalBytes`/`imagesBytes`/`volumesBytes` 兼容字段，`verbose: true` 透传原始 `--verbose` JSON。`system_start` 仅检查连接；`system_stop` 明确返回不支持。引擎安装、启停和数据目录由外部管理。

`container_list` 返回的 `id` 可直接用于 `container_inspect`、`container_exec`、`container_logs` 和 `container_stop`。创建容器时，名称限 63 字符，且不自动拉取缺失镜像。`container_create` 的 `ports` 支持 `{hostIp?, host, container, proto?}` 对象或 `[hostIp:]host:container[/tcp|udp]` 字符串（例如 `127.0.0.1:8080:80`、`[::1]:8080:80`）；`mounts` 支持 `bind`（默认，需宿主 `source`）、`volume`（需命名卷 `source`）与 `tmpfs`（无需 `source`），`target` 须为容器内绝对路径。

`container_logs` 一次性读取容器日志。`tail` 默认 100 行，`since` 接受 Docker 支持的时间戳、Unix 时间或相对时长。`stdout` 和 `stderr` 各最多 64 KiB，保留 Docker 原始时间戳。任一输出超限时，`truncated` 为 `true`。可将时间戳原样传回 `since` 续读。

镜像接受 `name:tag`、`name@sha256:digest` 与镜像 ID。Dockerfile 大小不设固定上限。挂载聚合支持 `bind`、`volume`、`tmpfs`，卷由引擎管理，不能把远程引擎路径当宿主路径。`mount_volume_delete` 在删除前检查容器引用、内置角色标签及项目/Kubernetes 保护记录（`builtin`/`inUse`/`retained`）；`mount_volume_prune` 发现未在用但受 `retained`/`builtin` 保护的卷时拒绝批量清理并返回 `CONFLICT`。

`compose_config` 默认 `mode: "static"`，只校验现有绝对本地路径的 Compose 文件（`file`），不展开变量、不加载外部环境文件，也不启动或连接引擎。可选 `summary: true` 只返回服务名和隔离设置，不返回原始 YAML、镜像配置或宿主机路径。拒绝符号链接、`include`、`extends`、`env_file`、`label_file` 等外部引用。

显式 `mode: "effective"` 调用原生 Compose 合并与插值（`--format json`）。传 `file` 或有序的 `files`，可另传有序 `envFiles`、`profiles` 和 `projectName`。文件参数使用 Docker CLI 所在主机的绝对路径。返回 `valid: true` 与 `config`，字段保留 Compose 渲染后的原值（可能包含环境变量值）。校验失败使用统一的结构化工具错误。

`compose_up` 复用生效配置的文件、环境文件、profiles 和项目名。`services` 选择启动目标，`noDeps`、`wait` 和 `forceRecreate` 对应原生 Compose 参数。`build`、`noBuild` 与 `pull` 控制构建和拉取，`dryRun` 使用 Compose 全局参数。传入绝对管理目录 `path` 后，GCM 核对实际 Compose 项目和目录归属，并登记此次创建的完整容器 ID。`wait` 失败也会登记已创建且归属可核实的容器。目录模式省略 `pull` 时采用 Compose 配置的拉取策略；省略 `path` 时默认 `missing`。

`compose_list` 可按 `path`、`projectName` 和 `service` 过滤。返回容器 ID、运行状态及 Docker 原生 `health`（无健康检查时为 `null`）。`compose_events` 查询引擎保留的 `create`、`start`、`die` 和 `oom` 事件，可叠加 `projectName`、`service`、完整 `containerId` 及绝对 `path`。目录以完整容器 ID 的登记归属为准，符号链接别名与规范路径等价，独立登记的父子目录分别匹配。每条记录包含 `action`、`containerId`、Unix 秒 `time` 和十进制纳秒字符串 `timeNano`；`die` 事件带 `exitCode` 和 `execDuration`。

`compose_exec`、`compose_logs` 和 `compose_stop` 使用相同的 Compose 输入，核对管理目录 `path` 与项目归属，均要求 `service`。

`compose_run` 使用相同的管理目录、项目和服务输入，沿用服务网络、挂载和环境。`entrypoint` 和 `command` 可分别覆盖入口点与 argv。`stdin` 一次性传入 UTF-8 文本后关闭，始终以非 TTY 执行。`volumes` 逐项传给原生 `--volume`。`noDeps: true` 跳过依赖启动。正常或非零退出均返回完整 `containerId`、经运行时核验的 `exitCode`、`stdout`、`stderr` 和 `truncated`（两路各最多 64 KiB）。默认取得退出证据后按完整 ID 回收任务容器，`removed` 表示回收是否确认。`rm: false` 按管理目录登记退出的容器；回收或登记未确认时附 `resourceWarning`。

传入 `background: true` 提交后台任务，立即返回 `taskId` 和 `state: "starting"`。用 `compose_task_status` 查询，`compose_task_wait` 等待实际退出，`compose_task_list` 列出当前进程内任务。任务记录仅保存在当前 GCM 进程内。`compose_task_cancel` 核对容器身份后调用 Docker 停止，返回 `stopStatus`（`stopConfirmed`、`alreadyExited` 或 `exitConfirmed`）。

`compose_down` 使用标准 down 停止并移除项目容器与网络，`removeOrphans` 删除孤立容器（不表示保留网络）；可选传入 `path`（须同时提供 `file`）以核对已登记管理目录并加锁。`removeVolumes` 默认 `false`；设为 `true` 时**必须提供 `file`**，会传入 `--volumes` 永久删除 Compose 文件声明的命名卷及关联匿名卷，调用前须与用户确认。

## 本机 Kubernetes

### 目标核实

GCM 支持所有已核实的本机回环 Kubernetes 集群，不限于单一发行版或引擎：

- **kubeconfig 加载**：优先读取 `KUBECONFIG`（支持冒号分隔的多文件按顺序合并）；未设置时依次回退到 `~/.kube/config` 与 `~/.orbstack/k8s/config.yml`。
- **端点与传输限制**：仅接受 `https://` 且主机为 `127.0.0.1`、`localhost`、`::1` 或 `[::1]` 的当前 context 端点，且不含 userinfo、query、fragment 或非根路径。直连 API，绕过系统代理。
- **TLS 与认证**：必须提供 `certificate-authority-data` 或 `certificate-authority`（不信任系统根证书）；支持客户端证书加私钥（`client-certificate`/`client-key` 或对应 `-data`），以及 Bearer `token` / `tokenFile`。
- **拒绝项**：远程主机、`insecure-skip-tls-verify: true`、`proxy-url`、`exec` 与 `auth-provider` 均被拒绝并返回 `RUNTIME_UNAVAILABLE`。
- **身份核实与缓存**：通过读取 `/api/v1/namespaces/kube-system` 的 `metadata.uid` 作为稳定 `targetId`；会话按 kubeconfig 路径与文件指纹缓存 15 秒。页面和 MCP 共用目标核实与服务入口。

### 命名空间与资源查询

`kubernetes_namespace_list` 返回当前目标的 `context`、`server`、`targetId` 与按名称排序的命名空间。`kube-system`、`kube-public`、`kube-node-lease` 归为系统；其他按 `targetId` 与命名空间 UID 区分 `workspace`、`public` 和 `unassociated`。

`kubernetes_namespace_register_public` 接受 `targetId`、`namespace` 和 `namespaceUid`，持有归属记录锁并再次核验身份后写入本机记录，同步匹配既有未关联联测成员。`kubernetes_namespace_unregister_public` 解除公共区保护并将匹配联测成员改回未关联；原目标永久不可达或已重置时，方可显式传 `stale: true` 跳过目标核验（若原目标仍存在会解除其工作区保护）。存在公共区记录时本机归属库使用 v6，最后一条解除后恢复兼容 v5 格式。

`kubernetes_resource_list` 分页返回命名空间内 13 种受支持资源：`Deployment`、`Service`、`ReplicaSet`、`Job`、`Pod`、`ConfigMap`、`Secret`、`PersistentVolumeClaim`、`Ingress`、`StatefulSet`、`DaemonSet`、`CronJob`、`HorizontalPodAutoscaler`。保留原生 `ownerReferences`；可传 `targetId` 与 `namespaceUid` 校验连续性，变化时返回 `CONFLICT`。

`kubernetes_resource_get` 读取单个受支持资源的原始 JSON（含 `metadata.uid` 与 `metadata.resourceVersion`）。读取 `Secret` 时默认将 `data` 与 `stringData` 脱敏为 `[REDACTED]` 并移除 `last-applied-configuration` 注解；仅通过 `gcm_call` 显式传 `includeSecretData: true` 时返回原始值（`gcm_query` 拒绝 `includeSecretData: true`，且禁止读取 `kube-system`、`kube-public`、`kube-node-lease` 的 Secret 明文）。通用只读排障优先通过 `gcm_query` 调用 `kubernetes_pod_logs`、`kubernetes_event_list` 与 `kubernetes_resource_get`。

`kubernetes_workload_scale`、`kubernetes_workload_restart` 与 `kubernetes_resource_delete` 均要求传入来自 `kubernetes_resource_get` 的 `uid` 和 `resourceVersion` 前置条件，并拒绝系统命名空间。`kubernetes_terminal_pods_cleanup` 默认 `dryRun: true` 预览终态 Pod（`Succeeded`/`Failed`/`Evicted`），设为 `false` 时仅删除 `approvedUids` 中且未受保护的候选。

### 工作区服务与测试

`kubernetes_workspace_services_start` 接受绝对管理目录 `directory` 与目录内配置文件绝对路径列表 `files`（原生 `apps/v1` Deployment 与 `v1` Service，所有对象须指向同一命名空间），为目录创建或复用工作区命名空间并应用配置。

`kubernetes_workspace_test_start` 提交原生 `batch/v1` Job（支持 `NonIndexed`、`parallelism: 1`、正整数 `completions`，拒绝 `ttlSecondsAfterFinished`）。上轮仍在运行或状态无法确认时拒绝提交；核实后可能恢复执行旧轮次回收，因此标记 `destructive: true`。`kubernetes_workspace_test_status` 与 `kubernetes_workspace_test_logs`（最多 1000 行、256 KiB）会同步本机轮次记录，因此 `readOnly` 为 `false`。顺序多完成 Job 的日志须指定 `podUid`。

`kubernetes_workspace_test_cancel` 通过原生挂起终止活动 Pod，核实停止后报告 `cancelled` 并处理本轮对象，保留上一轮结果。当前轮次回收经 `cleanupState` 反馈，旧轮经 `cleanup`，同轮重试 Pod 经 `retryPodCleanup`。`accepted` 与 `deleting` 仍在进行中，`gone` 表示原对象已不存在。卡住或失联的本地轮次记录可用 `kubernetes_workspace_test_abandon` 结束，失效命名空间记录可用 `kubernetes_namespace_unregister_stale` 注销；两者均不删除集群对象。

### Agent 收尾

1. 启动时记录管理目录、目标 ID、命名空间及其 UID、测试轮次 ID，以及本次应用的 Deployment 和 Service。
2. 成功、失败或取消后，用 `kubernetes_workspace_test_status` 核对结果，用 `kubernetes_workspace_test_logs` 取得所需日志，用 `kubernetes_resource_list` 核对本次服务状态。
3. 保留后续联测所需服务、公共服务、持久卷与归属不明资源。`Pending`（如 `ErrImageNeverPull`）按当前工作负载未就绪报告。确认不再需要的测试服务，先经 `kubernetes_resource_get` 核对归属、依赖并获取 `uid`/`resourceVersion`，获批后用 `kubernetes_workload_scale` 缩容（或用 `kubernetes_resource_delete` 删除、`kubernetes_terminal_pods_cleanup` 清理终态 Pod）。
4. 结论中分别列出仍在运行、已保留、确认已回收和待处理的资源，注明未能核实对象的名称和原因。

### 联测服务

`kubernetes_joint_test_bind` 绑定工作区 Service 或既有共享依赖到联测组（仅写本地记录）。`kubernetes_joint_test_list` 分页列出组名，`kubernetes_joint_test_status` 按 `EndpointSlice` 就绪状态返回 `waiting` 或 `ready`。`kubernetes_joint_test_unbind` 与 `kubernetes_joint_test_delete` 分别解除成员绑定和删除联测组本地记录，不删除集群资源。

## 镜像归档

- `image_save` 接受镜像 `reference` 与本机绝对 `path`（`.tar`），调用标准 `docker image save`，不覆盖已有文件，返回 `context`、`bytes` 和 `sha256`。
- `image_archive_checksum` 计算 GCM 本机现有非空普通 `.tar` 的 64 位小写 SHA-256（拒绝符号链接），供导入前校验。
- `image_load` 接受 `path`、`expectedSha256` 及 `confirmTagChanges: true`。GCM 对临时副本重校验后执行 `docker image load`；校验不通过不触及镜像。Docker 可能覆盖同名 tag，不启动容器。
- 文件路径始终位于 **GCM 所在电脑**；远程 context 由 Docker CLI 传输。导入超时或中断后先检查目标镜像，不要直接假设未导入。

## 结果、目录与 A/B/C 资源回收

### 镜像删除审计与保留

- `image_delete_audit`（旧版兼容）与 `image_deletion_audit`（推荐扩展版，新增 `source` 来源筛选与 `includeEngineId` 开关）均支持经 `gcm_query` 只读查询。
- `since` 和 `until` 使用含时区、包含边界的 RFC 3339 时间；`project`、`reference`、`imageId`、`result`（`deleted`、`retained`、`failed`、`tagRemoved`、`pending`）与 `source`（`mcp`、`ui`、`approvedCleanup`、`projectReclaim`、`publishDeleteLocal`、`publishRollback`、`service`、`automaticHistory`）均精确匹配。按时间倒序分页。
- 审计保存在 GCM 本机 SQLite 数据库（保留 7 天，启动与本机零点每自然日最多清理一次）；首次建库前查询返回空页，不初始化数据库。
- 镜像 `keep` 按运行时镜像 ID 生效，覆盖该内容的全部 tag、摘要引用与 ID。`image_delete`、`image_prune`、`project_cleanup_execute`、`project_reclaim` 与 `project_publish(deleteLocal: true)` 均在删除前重查最新保留记录。

### 管理目录与未关联资源

- `directory_list`、`directory_register` 与 `directory_unregister` 均为纯元数据操作：不会修改磁盘文件，绝不删除任何 Docker/Kubernetes 对象，也**不会手动认领未关联的历史资源**。
- `directory_unregister` 允许目录已在磁盘缺失；若存在进行中的回收或未完成意图将被阻止；未登记时返回 `removed: false`。
- `resource_protection_list` 只读查询 `image`、`volume`、`network` 的保护分组、归属目录、引用与保护原因，不签发或替换清理审批。

### A/B/C 分级回收

纯只读预览优先经 `gcm_query` 调用 `project_cleanup_preview(path, mode)`，不会签发审批计划。`project_cleanup_plan` 的显式 `mode`（`history`/`workspace`/`deep`）仅接受 `path`（不可与 `project` 同传）；`prepareApproval` 仅支持 `workspace` 或 `deep`。

- **A 级（`mode: "history"`）**：安全历史，涵盖被替代的镜像与测试历史、已确认 `resultsCollected: true` 的 Compose 留存容器。多目录批量清理**仅**支持 A 级留存容器（`project_cleanup_history_batch_plan` / `project_cleanup_history_batch_execute`），禁止跨目录 B/C 批量。省略 `mode` 时沿用旧范围并签发 30 分钟审批计划。
- **B 级（`mode: "workspace"`）**：释放管理目录内符合条件的独占、可重建 Docker 与 Kubernetes 对象，保留数据卷和命名空间。传 `prepareApproval: true` 签发 30 分钟审批计划，须逐项确认后经 `project_cleanup_execute` 执行。
- **C 级（`mode: "deep"`，即 `mode=deep`）**：逐卷深度清理。仅在工作区已释放且用户明确要求时，以 `mode: "deep"` 与 `prepareApproval: true` 申请独立计划。执行 `project_cleanup_execute` 时必须逐卷二次确认：`approved` 只能包含 1 个卷 ID，且 `confirmedVolume` 必须与该唯一 ID 完全一致。禁止从 A/B 级自动升级，禁止与 `preauthorized: true` 并用。

### 暂停与恢复（`workspaceAction`）及普通容器停止

- 在 `project_cleanup_plan` 中配合 `path`、`mode: "workspace"`、`prepareApproval: true` 传入 `workspaceAction: "pause"` 或 `"resume"`，生成独立审批计划后再经 `project_cleanup_execute` 执行。
- `pause` 停止符合条件的运行中容器或将 Deployment 缩至 0；`resume` 仅列出并恢复本次 GCM 进程内确认暂停成功且身份/状态匹配的对象。暂停记录（`_pausedWorkspaces`）**仅保存在内存中，不跨重启持久化**；应用重启后须按当前项目配置重新启动。
- **普通容器停止边界**：在手动审批的工作区释放或暂停计划中，未声明 `io.ghost233.gcm.rollout.url` 标签的运行中普通容器（无活动 exec、无外部依赖且满足独占/归属条件）可进入候选并标记 `drainMode: "standardGracefulStop"`，审批后直接通过标准 `docker stop` 优雅停止（等待容器 `StopTimeout` 或默认 10 秒；暂停保留容器，释放再移除容器可写层，均保留数据卷与宿主挂载）。声明了 `io.ghost233.gcm.rollout.url` 的容器仍先按本机 HTTP 排空探针完成排空再停止。

### Agent B 级预授权收尾

仅当目录已开启 B 级预授权且任务明确结束时，按单个管理目录调用 `project_cleanup_plan(path, mode: "workspace", prepareApproval: true, preauthorized: true)`（不可与 `workspaceAction` 并用）。响应满足 `preauthorized: true`、`executable: true`、`requiresApproval: false` 且存在 `planId` 时，方可调用 `project_cleanup_execute(path, planId, approved, preauthorized: true)`（禁止携带 `confirmedVolume`）。

与手动审批不同，**预授权自动收尾**要求运行中（或声明了探针的）容器必须通过本机 HTTP GET 探针 `io.ghost233.gcm.rollout.url` 核验 `workspaceRelease`（同时满足 `exclusive: true`、`taskEnded: true`、`rebuildable: true`、`admissionClosed: true`、`inFlight: 0`）。缺少探针或证据不足的对象标记 `taskEndUnverified` 并保留，不自动提交排空请求，也不自动升级为普通审批或 C 级清理。

### 回执、重查、启动盘点与策略

- **`project_cleanup_records`**：按 `path` 与可选 `planId` 分页读取回执（支持重启后查询，不重放删除）。`deleted`/`alreadyAbsent` 表示已核实不存在，`pending`/`submitted` 可附当前观察 `present`/`absent`/`unavailable`；深度清理卷记录的 `volumeResult` 分列原生资源、回收策略与底层数据后果。
- **`project_cleanup_recheck`**：按 `path` 与原 `planId` 重查原失败与在途项，不向引擎提交删除。在途项确认消失且登记身份匹配时结算本地登记与回执（`reconciliation: "settled"`，否则 `"deferred"`）；仍安全的原失败项获得新 `planId`。
- **`project_startup_inventory`**：只读查询本次应用启动后的后台盘点内存快照（`status`: `notStarted`/`running`/`complete`/`partial`）。引擎变化或身份未知时报告 `engineChanged`/`engineIdentityUnverified` 并保留原回执待核对。
- **`project_cleanup_policy` / `project_cleanup_policy_tighten`**：读取或收紧目录策略（`disableImageHistory`、`disableWorkspacePreauthorization`、`enableLongTermRetention`）。开启自动回收、授予 B 级预授权、管理树策略或解除长期保留须在桌面完成。树授权仅作用于启用后首次登记的规范子目录。

依赖镜像与缓存按输入复用，SDK 提前准备，最终组装和启动时不安装 SDK；临时测试数据留在容器内，先取回结果再清理。

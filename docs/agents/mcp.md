# MCP 接入指南

Ghost Container Manager（GCM）内嵌 MCP server，把 Docker、Compose 与本机 Kubernetes 的管理能力暴露给外部 agent。协议面只注册 3 个入口工具（`gcm_help`、`gcm_query`、`gcm_call`），背后通过单一注册表提供 124 个业务工具（9 个域）。完整工具表与行为细则见 [MCP 工具契约](../spec/mcp-tools.md)。

## 通道与发现

| 通道 | 入口 | 说明 |
| --- | --- | --- |
| Streamable HTTP | `http://127.0.0.1:35731/mcp` | 应用启动后自动监听（设置中可关闭或改端口），仅绑定回环地址 |
| stdio 瘦代理 | `dart run lib/mcp/stdio_proxy.dart [--port N] [--endpoint-file PATH]` | 换行分隔 JSON-RPC ↔ HTTP 转发代理（发布版 `.app` 亦内置 `Contents/MacOS/gcm-mcp-proxy`） |

服务端启动后，会在以下路径原子写入端点发现文件 `mcp-endpoint.json`（包含 `url`、`port`、`pid` 与 `version`），停止时仅在 `pid` 匹配时清理：

```text
~/Library/Application Support/com.ghost233.ghostcontainermanager/mcp-endpoint.json
```

stdio 代理（`gcm-mcp-proxy` / `stdio_proxy.dart`）支持 `mcp-session-id` 透传、SSE 解包、并发请求、遇到 `404` 会话失效或应用重启时自动恢复，以及 EOF 时发送 `DELETE` 关闭会话。端点解析优先级：`--port` → `--endpoint-file`（未传时读取默认 `mcp-endpoint.json`）→ `GCM_MCP_PORT` → `http://127.0.0.1:35731/mcp`。

### 安全与限额

- **`Origin` 头默认拒绝**：服务端默认不配置 `allowedOrigins`，携带任意 `Origin` 头的 HTTP 请求均返回 `403`（不做任意回环 `Origin` 反射），并剥离 `access-control-*` 响应头。
- **`Host` 头校验**：仅接受 `127.0.0.1`、`localhost`、`::1`（含 `[::1]`）或绑定地址，其余返回 `403`。
- **限额**：请求体上限 4 MiB（`413`），读取超时 30 秒（`408`），并发会话上限 64（LRU 淘汰，空闲 TTL 30 分钟）。
- **Secret 脱敏**：`kubernetes_resource_get` 默认将 `Secret` 的 `data`/`stringData` 脱敏为 `[REDACTED]` 并移除 `last-applied-configuration` 注解；仅传 `includeSecretData: true` 时返回原始值。`gcm_query` 会拒绝 `kubernetes_resource_get(includeSecretData: true)`，读取明文必须改用 `gcm_call`。

## 项目脚本接入

用仓库的 Dart 运行 `scripts/gcm_mcp.dart`，显式传入当前 GCM 设置中的 Streamable HTTP 地址 `http://127.0.0.1:<端口>/mcp`。每次启动执行一次 MCP 握手与一次工具请求：`help` 调用 `gcm_help`（可传 `{}`、`{"domain":"compose"}`、`{"query":"audit"}`、`{"tool":"compose_run"}` 或 `{"tools":["..."]}`）；`call TOOL` 经 `gcm_call` 传递工具名与业务参数（`gcm_call` 对所有 124 个工具保持兼容）。目录级工具通常要求传入管理目录的绝对 `path`。

标准输入接收单个 UTF-8 JSON 对象 `{"arguments":{...}}`，写完后关闭；标准输出返回一行 UTF-8 JSON。Node 可从任意工作目录直接用绝对路径调用，无需额外依赖。

```js
import { spawnSync } from "node:child_process";

const dart = process.env.GCM_DART;
const script = process.env.GCM_MCP_SCRIPT; // Absolute path to scripts/gcm_mcp.dart
const endpoint = process.env.GCM_MCP_ENDPOINT; // http://127.0.0.1:35731/mcp

function gcm(operation, args = {}) {
  const child = spawnSync(dart, [script, "--endpoint", endpoint, ...operation], {
    input: JSON.stringify({ arguments: args }),
    encoding: "utf8",
  });
  if (child.error) throw child.error;
  if (child.signal) throw new Error(`GCM client interrupted by ${child.signal}`);
  return { status: child.status, ...JSON.parse(child.stdout) };
}

const catalog = gcm(["help"], { tool: "compose_run" });
const status = gcm(["call", "system_status"]);
```

| `outcome` | 进程退出码 | JSON 字段 |
| --- | --- | --- |
| `success` | `0` | `result` 含完整 MCP 工具结果；有业务退出码时附 `businessExitCode`。 |
| `business_exit` | 原始业务退出码（`1` 到 `255`），其他值用 `1` | `result` 和原始整数 `businessExitCode`。 |
| `tool_error` | `65` | `result` 保留 `isError`、文本及结构化错误。 |
| `transport_error` | `69` | `error` 含连接或 HTTP 失败信息。 |
| `protocol_error` | `70` | `error` 保留 JSON-RPC 错误对象或格式错误说明。 |
| `input_error` | `64` | `error` 说明参数或标准输入格式错误。 |

在调用方先按 `outcome` 判断结果类别，避免把业务退出码和客户端退出码混淆。`result.structuredContent` 与 `result.content` 保持业务字段一致。

## 项目容器运行规则

当前执行约定统一使用 Docker 兼容接口与标准 Docker Compose，底层引擎由现有 context、`DOCKER_HOST`、TLS 与凭据决定。项目 Compose 可使用标准 Docker Compose 能力；校验配置与生效结果请统一调用 MCP 工具 `compose_config`（默认 `mode: "static"`，需要合并与插值时使用 `mode: "effective"`），不要在 agent 流程中直接运行裸 Compose CLI。

项目工程中的容器应维护 Compose 文件及配套环境配置，固定镜像、命令、环境变量、端口、挂载、网络、运行用户、标签和资源限制。agent 操作前先读取配置；缺失时补齐，参数变化先更新配置再执行并核验。

已声明服务优先使用 `compose_up`。`container_create` 与 `project_test` 仍可使用，但实际运行参数须与项目配置一致。日常源码编译和测试可通过 `container_exec` 在已有开发容器内执行。

依赖约束保持：复用匹配输入的工具链、依赖镜像和编译缓存；SDK 与传递依赖提前下载、校验和准备，最终镜像组装及启动时不安装 SDK。临时测试数据默认留在容器内，取回必要结果后随容器销毁；仅为必要持久化或输入输出交换挂载宿主目录。项目独立维护资源关系，清理先预览、确认范围后再执行；不为替代资源强制停止仍在运行的旧容器。业务层不引入 Session ID、Goal ID、task GUID 或心跳租约。

## 工具发现：`gcm_help`

`tools/list` 只返回 `gcm_help`、`gcm_query` 与 `gcm_call` 三个入口工具。`gcm_help` 支持五种模式：

- **默认模式** `gcm_help({})`：返回全部 124 个业务工具，按 9 个域分组：`system(8)`、`container(18)`、`image(14)`、`mount(7)`、`network(7)`、`compose(18)`、`project(26)`、`registry(3)`、`kubernetes(23)`。
- **领域模式** `gcm_help({"domain": "container"})`：只返回单个域的工具清单；未知域返回 `INVALID_ARGUMENT` 及合法域清单。
- **关键字模式** `gcm_help({"query": "audit"})`：对 `name`、`title`、`domain`、`description` 做不区分大小写的子串匹配；可与 `domain` 组合。
- **单工具模式** `gcm_help({"tool": "container_create"})`：返回 `{mode: "tool", catalogRevision, tool: {name, title, domain, description, inputSchema, outputSchema, annotations, example, meta}}`，其中 `example` 可直接通过 `inputSchema` 校验。未知工具返回 `NOT_FOUND` 并附相近建议与完整清单。
- **批量模式** `gcm_help({"tools": ["system_status", "system_df"]})`：一次返回 1 到 10 个工具的完整定义（`mode: "tools"`）。

`tool` 与 `domain`/`tools`/`query` 互斥；`tools` 与 `domain`/`tool`/`query` 互斥。所有响应都携带 `catalogRevision`（注册表规范化 JSON 的 SHA-256 前 12 位小写 hex），目录不变则哈希不变，客户端应按它缓存并在变化时刷新。

## 工具调用：`gcm_query` 与 `gcm_call`

- **`gcm_query({"tool": "<只读工具名>", "arguments": {...}})`**：增量只读入口，外层标记 `readOnlyHint: true`。服务端在分发前强制检查 `readOnlyHint == true`；传入非只读工具会返回 `INVALID_ARGUMENT` 并提示改用 `gcm_call`，处理函数不执行。`gcm_query` 同样拒绝 `kubernetes_resource_get(includeSecretData: true)`，读取明文 `Secret` 须改用 `gcm_call`。只读查询（例如 `system_status`、`project_cleanup_preview`、`image_deletion_audit`、`kubernetes_resource_get`）应优先使用 `gcm_query`，减少宿主的破坏性审批提示。
- **`gcm_call({"tool": "<工具名>", "arguments": {...}})`**：通用入口，用于全部写/变更与破坏性操作，同时对只读工具保持向后兼容。外层保守标记 `destructiveHint: true`（见 [ADR-0003](../adr/0003-conservative-gcm-call-annotation.md)）。

两者在调用处理函数前均用 `mcp_dart` 内建 JSON Schema 校验器校验 `arguments`；非法或未知字段返回 `isError: true` 与 `INVALID_ARGUMENT`，处理函数不执行。

```jsonc
// gcm_query system_status
{"level": "ready", "ready": true, "cliVersion": "29.8.2",
 "apiServerVersion": "28.1.0", "versionSupported": true,
 "status": "running", "context": "default", "composeVersion": "2.35.0",
 "resources": {"containersRunning": 11, "containersTotal": 32, "images": 159}}

// gcm_query project_list {"limit": 3}
{"projects": [{"project": "coinhub", "images": [...], "containers": 0}, ...],
 "total": 9, "returned": 3, "hasMore": true, "nextOffset": 3}

// gcm_query image_list {"limit": 2, "offset": 2}
{"images": [...], "total": 159, "returned": 2, "hasMore": true, "nextOffset": 4}
```

列表工具遵循 [ADR-0004](../adr/0004-list-pagination-contract.md)：`limit` 默认 50、上限 500，`offset` 默认 0；响应携带 `total`、`returned`、`hasMore`、`nextOffset`（末页为 `null`）。`image_list` 按 `reference` 升序，`container_list` 按 `id` 升序。镜像与容器视图来自同一 Docker 端点，不对引擎基础设施按品牌额外过滤。

## 目录、A/B/C 清理与工作区启停

管理目录通过 `directory_list`、`directory_register` 和 `directory_unregister` 管理（在注册表中归属 `project` 域）。三者均为纯元数据操作：不修改磁盘文件，绝不删除任何 Docker/Kubernetes 对象，也不会手动认领未关联的历史资源。

清理严格区分 A/B/C 三级，并始终遵循“先预览、再审批、执行前重查”：

1. **只读预览**：经 `gcm_query` 调用 `project_cleanup_preview({"path": "/abs/dir", "mode": "history|workspace|deep"})`。预览不会签发审批计划，也不会登记资源。
2. **A 级（`history`）**：清理被替代镜像、过期测试历史或已确认 `resultsCollected: true` 的 Compose 留存容器。跨目录批量操作**仅**支持 A 级留存容器（`project_cleanup_history_batch_plan` / `project_cleanup_history_batch_execute`），禁止跨目录 B/C 批量。
3. **B 级（`workspace`）**：传 `project_cleanup_plan({"path": "/abs/dir", "mode": "workspace", "prepareApproval": true})` 签发 30 分钟审批计划，逐项确认后经 `project_cleanup_execute` 执行。释放不删除 Compose 配置、数据卷、命名空间或宿主文件。
4. **C 级（`mode=deep`）**：仅在工作区释放后、由用户明确要求时调用 `project_cleanup_plan({"path": "/abs/dir", "mode": "deep", "prepareApproval": true})` 申请独立计划。执行时必须逐卷二次确认：`approved` 只能包含 1 个卷 ID，且 `confirmedVolume` 必须等于该唯一 ID；不得从 A/B 自动升级，禁止与 `preauthorized: true` 并用。

`prepareApproval` 仅支持指定 `path` 的 `workspace` 或 `deep` 模式；省略 `mode` 沿用旧范围的 30 分钟审批计划。计划有效期 30 分钟且只能执行一次，应用重启或同范围新计划会使旧计划失效。

```jsonc
// 1. 登记已有临时容器（结果未取回时保持 false）
{"tool":"project_resource_record","arguments":{"project":"myapp","kind":"container","reference":"test-old","purpose":"test","temporary":true,"resultsCollected":true}}
// 2. 只读预览工作区（走 gcm_query）
{"tool":"project_cleanup_preview","arguments":{"path":"/abs/myapp","mode":"workspace"}}
// 3. 签发 B 级审批计划（走 gcm_call）
{"tool":"project_cleanup_plan","arguments":{"path":"/abs/myapp","mode":"workspace","prepareApproval":true}}
// 4. 执行获批候选（可只批部分）
{"tool":"project_cleanup_execute","arguments":{"path":"/abs/myapp","planId":"<planId>","approved":["<candidate-id>"]}}
```

### 暂停、恢复与排空探针

在工作区审批请求中加入 `workspaceAction: "pause"` 或 `"resume"`（仅配合 `path`、`mode: "workspace"`、`prepareApproval: true`），再将 `planId` 与 `approved` 传给 `project_cleanup_execute`。暂停记录仅保存在当前进程内存（`_pausedWorkspaces`），不跨重启持久化；`resume` 只能恢复本次运行中确认暂停成功且身份匹配的对象，应用重启后须按当前配置重新启动。

- **带排空探针的容器**：声明标签 `io.ghost233.gcm.rollout.url`（指向本机 `http://127.0.0.1:<port>/<path>`）时，GCM 先通过 GET 核验 `workspaceRelease`（含完整 `containerId`、`exclusive`、`canDrain`/`admissionClosed`/`inFlight`），获批后 POST `{"action":"drainForRelease","containerId":"<完整容器 ID>"}` 并确认 `admissionClosed: true` 且 `inFlight: 0` 再停止。
- **普通容器（无 `io.ghost233.gcm.rollout.url`）**：在手动审批的工作区释放或暂停计划中，满足独占、归属且无活动 exec 的普通运行中容器仍可进入候选，标记 `drainMode: "standardGracefulStop"`，审批后直接通过标准 `docker stop` 优雅停止（暂停保留容器，释放再移除容器可写层）。
- **B 级预授权（`preauthorized: true`）**：自动收尾仍强制要求通过 `io.ghost233.gcm.rollout.url` 探针核验任务结束证据（`taskEnded: true` 等），缺少探针的对象保留为 `taskEndUnverified`。

执行结果中：`deleted` 表示删除后已核实不存在；`alreadyAbsent` 表示此前已不存在；`pending` 表示仍在途或待核对；`skipped` 表示条件变化或保护生效；`failed` 表示执行失败。

## 镜像保留与删除审计

`keep=true` 按镜像内容 ID 生效，不依赖 `ghostcontainer.toml`。任一项目对同一镜像 ID 的 `keep` 会保护其全部 tag、摘要引用与镜像 ID。

```jsonc
// 冻结评测依赖；省略 keep 的后续更新沿用原值
{"tool":"project_resource_record","arguments":{"project":"zx-bench","kind":"image","reference":"bench/runtime:22","purpose":"frozen runtime","keep":true}}
// tag 改绑后按记录 ID 解除旧内容的保留（记录 ID 来自 project_get.resources）
{"tool":"project_resource_release_keep","arguments":{"project":"zx-bench","recordId":"<资源 ID>"}}
```

`image_delete`、`image_prune`、`project_cleanup_execute`、`project_reclaim`、`project_publish(deleteLocal: true)` 与发布失败回滚清理均在删除前重查最新保留记录；被拒删除返回 `CONFLICT`。查询删除审计优先通过 `gcm_query` 调用 `image_deletion_audit`（支持 `source` 与 `includeEngineId`；原 `image_delete_audit` 保留用于向后兼容）。

## 握手探测 smoke 与发布核对

`scripts/mcp-handshake-smoke.sh [--port N]` 对运行中的 server 在 HTTP 与 stdio 双通道各做一次真实 `initialize` 握手，核对：

- `serverInfo.version` 非空且不等于 `"0.0.0"`；
- 响应包含 `protocolVersion` 与 `instructions`；
- `tools/list` 恰好为 `{gcm_help, gcm_query, gcm_call}` 三个入口工具。

输出为结构化 `ACCEPT <通道> <检查项> PASS|FAIL <详情>` 与 `RESULT smoke PASS|FAIL`；退出码 `0` 通过、`1` 失败、`2` 用法或环境错误。同一目录下的 `scripts/mcp_acceptance.dart` 还提供 `chain`、`concurrency`、`pagination`、`help-modes` 子命令。

发布出包（`scripts/build-release.sh` 通过 `--dart-define GCM_APP_VERSION=<版本>` 注入版本号）后逐项核对：

1. 启动出包应用，运行 `scripts/mcp-handshake-smoke.sh`，确认退出码为 `0` 且 `serverInfo.version` 等于发布版本号。
2. 运行 `dart scripts/mcp_acceptance.dart chain`、`concurrency` 与 `pagination`（需本机运行时存在若干容器/镜像）。
3. 在最小 macOS 26 环境安装 DMG 并重复核对（首次打开如触发 Gatekeeper，前往“系统设置 → 隐私与安全性 → 仍要打开”）。
4. 若本机曾运行旧版本，先退出旧实例，避免旧实例占用 `35731` 端口。

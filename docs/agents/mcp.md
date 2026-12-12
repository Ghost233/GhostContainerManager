# MCP 接入指南

Ghost Container Manager（GCM）内嵌一个 MCP server，把容器
运行时的管理能力暴露给外部 agent。本文档面向接入方：如何连接、如何发现
工具、如何调用，以及发布前的核对清单。

## 通道

| 通道 | 入口 | 说明 |
| --- | --- | --- |
| Streamable HTTP | `http://127.0.0.1:35731/mcp` | 应用启动后自动监听（设置中可关闭），仅回环地址 |
| stdio | `dart lib/mcp/stdio_proxy.dart --port 35731` | 换行分隔 JSON-RPC ↔ HTTP 的转发代理，供只支持 stdio 的宿主使用 |

应用设置中的 MCP 端口默认为 `35731`（`lib/features/settings/`），
stdio 代理用 `--port` 指向同一端口。代理本身无状态，可按需启停。

## 项目脚本接入

用仓库的 Dart 运行 `scripts/gcm_mcp.dart`，并显式传入当前 GCM 设置中的
本机 Streamable HTTP 地址 `http://127.0.0.1:<端口>/mcp`。每次启动进行一次
MCP 握手和一次工具请求。`help` 请求 `gcm_help`，可传 `{}`、`{"domain":"compose"}`
或 `{"tool":"compose_run"}`。`call TOOL` 通过 `gcm_call` 传递唯一工具名和业务参数。
业务参数依照当前目录返回的 schema 填写。目录级工具通常要求显式传入管理目录的绝对 `path`。

标准输入接收一个 UTF-8 JSON 对象 `{"arguments":{...}}`，写完后关闭。标准输出
返回一行 UTF-8 JSON。Node 可从任意工作目录用绝对路径启动入口，无需 `dart run` 或
安装 Node 依赖。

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
| `success` | `0` | `result` 含完整 MCP 工具结果。有业务退出码时也返回 `businessExitCode`。 |
| `business_exit` | 原始业务退出码（`1` 到 `255`），其他值用 `1` | `result` 和原始整数 `businessExitCode`。 |
| `tool_error` | `65` | `result` 保留 `isError`、文本及结构化错误。 |
| `transport_error` | `69` | `error` 含连接或 HTTP 失败信息。 |
| `protocol_error` | `70` | `error` 保留 JSON-RPC 错误对象（如服务端已发送），或说明响应格式错误。 |
| `input_error` | `64` | `error` 说明参数或标准输入格式错误。 |

在 Node 中先用 `outcome` 判断结果类别。同一数字可能既是业务退出码，也用于表示
客户端错误。`result.structuredContent` 保留业务字段，例如退出码、两路输出和容器 ID。
`project_cleanup_plan` 返回的 `planId`、`expiresAt`、`requiresApproval`、候选及保留条目
也通过原结果返回。需要执行清理时，调用方先取得明确审批，再按目录定义用该计划 ID
和获批资源 ID 发起单独的 `project_cleanup_execute` 请求。
显式 `mode: "workspace"` 默认只读；需要审批计划时同时传入管理目录 `path`
和 `prepareApproval: true`。其他显式模式不接受该参数，省略 `mode` 保持旧行为。

在工作区审批请求中加 `workspaceAction: "pause"` 或 `workspaceAction: "resume"`，
再将返回的 `planId`、同一 `path` 及获批 `approved` 传给 `project_cleanup_execute`。
暂停只停止已核实安全的运行中容器，或将符合条件的 Deployment 缩至零。恢复计划只列出本次 GCM
运行中确认暂停成功且身份和状态匹配的对象。读取 `changed` 核对成功项的原副本数和当前期望副本数，
另读 `skipped`、`failed` 和可用的实际就绪副本数。应用重启后按当前配置启动所需服务。

运行中工作负载要成为工作区释放或暂停候选，创建时需配置标签
`io.ghost233.gcm.rollout.url`，指向本机 `http://127.0.0.1:<port>/<path>` 排空接口。
GET 必须返回 JSON：

```json
{"workspaceRelease":{"containerId":"<完整容器 ID>","exclusive":true,"canDrain":true,"admissionClosed":false,"inFlight":0}}
```

旧的仅路由状态响应不能证明工作负载可释放。获批后，GCM 向同一地址 POST
`{"action":"drainForRelease","containerId":"<完整容器 ID>"}`，并通过 GET
确认 `admissionClosed: true` 且 `inFlight: 0`，再停止容器；若已满足排空状态，
可直接继续。排空或身份核验失败时保留容器。

执行结果的 `deleted` 表示删除后已核实不存在；`alreadyAbsent` 表示此前已不存在；
`pending` 表示提交或删除结果仍待核对；`skipped` 表示条件变化或保护规则阻止执行；
`failed` 表示执行失败。释放不会删除 Compose 配置、数据卷或宿主文件。

## 项目容器运行规则

当前执行约定统一使用 Docker 兼容接口与标准 `docker compose`，底层引擎由现有 context 或端点决定。项目 Compose 可使用标准 Docker Compose 能力，配置由标准 Compose 解析。先用 `docker compose config` 核验配置与目标端点。

GCM 后端统一使用 Docker CLI；`compose_up`、`compose_down` 调用标准 `docker compose`。连接设置沿用当前 context、DOCKER_HOST、TLS 和凭据。

项目工程中的容器应维护 Compose 文件及配套环境配置，固定镜像、命令、环境变量、端口、挂载、网络、运行用户、标签和资源限制。agent 操作前先读取配置；缺失时补齐，参数变化先更新配置，再执行并核验。

已声明服务优先使用 `compose_up`。`container_create`、`project_test` 和 CLI 直接运行仍可使用，但项目容器的实际运行参数应与配置一致。现有工具不会自动把 Compose 内容转换为这些工具的参数，调用方负责核对。日常源码编译和测试可通过 `container_exec` 在已有开发容器内执行。

依赖约束保持：复用匹配输入的工具链、依赖镜像和编译缓存，开发容器可复用或重建。SDK 与传递依赖提前下载、校验和准备，最终镜像组装及启动时不再安装。临时测试数据默认留在容器内，取回必要结果后随容器销毁；仅为必要持久化或输入输出交换挂载宿主目录。项目独立维护资源关系，清理先生成计划供 agent 确认，按确认范围执行；不为替代资源强制停止仍在运行的旧容器。

此规则通过 MCP 初始化 instructions 与相关工具帮助交付给 agent，不额外增加运行时禁止开关。

## 工具发现：gcm_help

server 采用精简注册：`tools/list` 只返回 `gcm_help` 与 `gcm_call` 两个
工具。业务工具经 `gcm_help` 发现、经 `gcm_call` 调用。`gcm_help`
支持三种模式：

**默认模式** `gcm_help({})` — 返回全部工具，按 8 个领域分组：

```json
{"usage": "...", "totalTools": 52, "domains": {
  "system":    ["system_status", "system_start", "system_stop"],
  "container": ["container_list", "container_inspect", "container_stats",
                "container_logs", "container_create", "container_start", "container_stop",
                "container_restart", "container_kill", "container_delete",
                "container_exec"],
  "image":     ["image_list", "image_inspect", "image_delete", "image_delete_audit",
                "image_pull", "image_save", "image_load"],
  "mount":     ["mount_list", "mount_inspect"],
  "network":   ["network_list", "network_get"],
  "compose":   ["compose_list", "compose_events", "compose_config", "compose_up", "compose_run",
                "compose_task_status", "compose_task_wait", "compose_task_cancel",
                "compose_exec", "compose_logs", "compose_stop", "compose_down"],
  "project":   ["project_list", "project_get", "project_init", "project_build",
                "project_test", "project_reclaim", "project_publish",
                "project_restore", "project_resource_record", "project_resource_release_keep",
                "project_cleanup_plan", "project_cleanup_execute"],
  "registry":  ["registry_status", "registry_start", "registry_stop"]}}
```

**领域模式** `gcm_help({"domain": "container"})` — 只返回该领域的工具
清单（上例返回 11 个容器工具）。合法域：system/container/image/mount/
network/compose/project/registry；未知域返回结构化中文错误
（`INVALID_ARGUMENT`，附合法域清单）。

**单工具模式** `gcm_help({"tool": "container_create"})` — 返回该工具的
完整定义：`{mode: "tool", catalogRevision, tool: {name, title, domain,
description, inputSchema, outputSchema, annotations, example, meta}}`。
其中 `example` 是一份必能通过该工具 inputSchema 校验的示例参数对象。
`domain` 与 `tool` 互斥，同传返回 `INVALID_ARGUMENT`；未知工具名返回
`NOT_FOUND` 并附全部合法工具名清单。

**catalogRevision**：三种模式的响应都带 `catalogRevision`（注册表内容
的规范化 SHA-256 哈希，前 12 位 hex）。目录不变则哈希不变——客户端可按
它缓存目录、变化时再刷新（server instructions 亦作此提示）。

## 工具调用：gcm_call

`gcm_call({"tool": "<工具名>", "arguments": {...}})` 分发到业务工具；分发
前对 `arguments` 做 JsonSchema 校验（mcp_dart 内建校验器），非法参数返回
结构化工具错误（`isError: true`，`error.code = "INVALID_ARGUMENT"`，中文
message 指明字段），handler 不会执行。注意 `gcm_call` 外层注解为
`destructiveHint: true`（保守：它可能分发到删除类工具）。

真实示例（验收快照）：

```jsonc
// gcm_call system_status
{"level": "ready", "ready": true, "cliVersion": "29.8.2",
 "apiServerVersion": "28.1.0", "versionSupported": true,
 "status": "running",
 "resources": {"containersRunning": 11, "containersTotal": 32,
               "images": 159}}

// gcm_call project_list {"limit": 3}
{"projects": [{"project": "coinhub", "images": [...], "containers": 0}, ...],
 "total": 9, "returned": 3, "hasMore": true, "nextOffset": 3}

// gcm_call image_list {"limit": 2, "offset": 2}
{"images": [...], "total": 159, "returned": 2, "hasMore": true,
 "nextOffset": 4}
```

列表类工具的分页信封见 ADR-0004：`limit`（默认 50，上限 500）、
`offset`；响应携带 `total` / `returned` / `hasMore` / `nextOffset`
（末页 `nextOffset` 为 `null`）。排序稳定：镜像按 `reference` 升序、
容器按 `name` 升序。

MCP 镜像与容器视图来自同一 Docker 端点，不对引擎基础设施按品牌额外过滤；数量核对需使用相同 context 与筛选条件。

## 握手探测 smoke

`scripts/mcp-handshake-smoke.sh [--port N]` 对运行中的 server 分别在
HTTP 与 stdio 通道各做一次真实 `initialize` 握手，断言：

- `serverInfo.version` 非空且不等于 `"0.0.0"`（防 release 构建丢失
  `GCM_APP_VERSION` 注入的回归，见 #32）；
- 响应含协议版本声明；
- `tools/list` 恰好为 `{gcm_help, gcm_call}`（防精简注册被意外展开）。

输出为结构化 `ACCEPT <通道> <检查项> PASS|FAIL <详情>` 行加一行
`RESULT smoke PASS|FAIL`；退出码 `0` 通过、`1` 失败、`2` 用法/环境错误。
dart 解析顺序：`GCM_DART` → PATH 上的 `dart` → `$GCM_FLUTTER_SDK` /
`$HOME/flutter` 的内置 dart-sdk。

同一目录下的 `scripts/mcp_acceptance.dart` 是 smoke 背后的完整验收客户
端，另有 `chain`（真实链路）、`concurrency`（并发一致性）、`pagination`
（大样本翻页 + CLI 对照）、`help-modes`（发现机制探测）子命令，均输出同
样格式的 `ACCEPT`/`RESULT` 行。

## 发布核对清单

发布出包（`scripts/build-release.sh` 会以 `--dart-define
GCM_APP_VERSION=<版本>` 注入版本号）后逐项核对：

1. 启动出包应用，运行 `scripts/mcp-handshake-smoke.sh`，退出码必须为
   `0`；`serverInfo.version` 应等于发布版本号而不是 `dev` 或 `0.0.0`。
2. `dart scripts/mcp_acceptance.dart chain` 双通道真实链路全绿。
3. `dart scripts/mcp_acceptance.dart concurrency` 与 `pagination`
   全绿（需要真实运行时上有若干容器/镜像）。
4. 在最小 macOS 26 虚拟机上安装 DMG 并重复 1–3（人工步骤，见 release
   流程文档）。
5. 若机器上装过旧版本：确认旧实例已退出，避免旧实例占用 35731 端口
   让探测打到旧 server（旧版本 `serverInfo.version` 为 `0.0.0`，正是
   smoke 要拦截的回归形态）。

## 项目清理的 agent 调用顺序

创建容器或使用历史资源后，用 `project_resource_record` 登记用途和关系；成功的 `project_build` 已登记镜像身份，调用方仍须补充依赖。通过 `project_get.resources` 获取资源 ID。修改记录时传入需要保留的完整元数据。

```jsonc
// 通过 gcm_call 登记一个已存在的临时容器，结果尚未取回时保持 false。
{"tool":"project_resource_record","arguments":{"project":"myapp","kind":"container","reference":"test-old","purpose":"test","temporary":true,"resultsCollected":true}}
// 获取计划，读取候选身份、关系、数据影响与保留原因。
{"tool":"project_cleanup_plan","arguments":{"project":"myapp"}}
// agent 确定可删除后，填入返回的计划 ID 和批准的候选 ID；只批部分也可以。
{"tool":"project_cleanup_execute","arguments":{"project":"myapp","planId":"<返回的 planId>","approved":["<候选资源 ID>"]}}
```

没有明确批准就不调用执行工具。计划 30 分钟有效且只能执行一次；新的同项目计划和应用重启会使旧计划失效。执行时状态或引用发生变化会跳过资源，报告不会自动重试或扩大范围。整项目 `project_reclaim` 仍会按既有参数停删资源，不用于此流程。

## 镜像保留

`keep=true` 按镜像内容身份生效，不需要 `ghostcontainer.toml`：用 `project_resource_record` 显式传 `project` 即可登记没有目录配置的项目。

```jsonc
// 冻结评测依赖；省略 keep 的后续更新沿用原值。
{"tool":"project_resource_record","arguments":{"project":"zx-bench","kind":"image","reference":"bench/runtime:22","purpose":"frozen runtime","keep":true}}
// tag 改绑后用记录 ID 解除旧内容的保留（记录 ID 来自 project_get.resources）。
{"tool":"project_resource_release_keep","arguments":{"project":"zx-bench","recordId":"<资源 ID>"}}
```

以下入口在每次删除前重查最新记录；任一项目对同一镜像 ID 的 `keep` 保护它的全部 tag、摘要引用与镜像 ID：`image_delete`、`project_cleanup_execute`、`project_reclaim`、`project_publish(deleteLocal:true)` 与发布失败的临时引用清理。

- 获批清理在预检阶段跳过受保护候选，`skipped[].reason` 为 `keep`、`identityChanged`、`ownerChanged` 或 `identityUnknown`，`failed` 只表示运行时错误。
- `project_reclaim(dryRun:true)` 返回 `imageCandidates`（引用 → 镜像 ID）；实际执行时传回 `approvedImages`，预览后新增保留、引用改绑或归属改变都会进入 `retained`。
- `project_publish(deleteLocal:true)` 对受保护的本地 tag 不发起删除，在 `retainedLocal` 报告原因；推送失败后只尝试回滚本次新建的 registry tag；若临时 tag 保留或回滚失败，推送错误的 `hint` 会说明。
- 被拒删除返回 `CONFLICT`，不会伪装成成功；这些检查只约束 GCM 发起的删除，外部 Docker 客户端不受影响。

# Ghost Container Manager

面向 macOS 26（Apple Silicon / arm64）的容器与本机 Kubernetes 管理工具。桌面界面、内置 MCP server 与 MacLauncher SDK 共用同一服务层，按管理目录跟踪资源归属、依赖与 A/B/C 分级回收。

## 支持范围

- **Docker 与 Compose**：通过标准 Docker CLI 连接当前 context、`DOCKER_HOST`、TLS 与凭据，编排使用标准 Docker Compose，不绑定底层引擎品牌，也不接管引擎的安装、启停或数据目录。
- **本机 Kubernetes**：支持所有已核实的本机回环集群（`https://` 且主机为 `127.0.0.1`、`localhost`、`::1` 或 `[::1]`），支持冒号分隔的多文件 `KUBECONFIG`、客户端证书与 Bearer `token`/`tokenFile`；拒绝远程主机、`insecure-skip-tls-verify: true`、`proxy-url`、`exec` 与 `auth-provider`。
- **桌面工作台**：11 个侧栏路由覆盖工作区（管理目录、资源回收）、Docker、Kubernetes 与系统（运行时、MCP、设置），支持 `⌘K` 快速跳转；不设独立概览仪表盘或独立构建历史页。
- **资源回收**：区分 A 级（安全历史，支持跨目录批量）、B 级（工作区释放/暂停/恢复，暂停状态仅存内存不跨重启持久化）与 C 级（逐卷深度清理，须逐卷二次确认）；目录登记与移除为纯元数据操作，不删除磁盘或容器对象，也不手动认领未关联历史资源。

## 安装（macOS 26）

仅提供 macOS arm64（Apple Silicon）构建产物，不提供 Intel/x64 包。从 GitHub Release 下载 `GhostContainerManager-<版本>.dmg` 并拖入“应用程序”。

首次打开未公证包时，如 macOS 26 Gatekeeper 拦截，先关闭弹窗，再前往 **系统设置 → 隐私与安全性 → 仍要打开** 放行。

升级前请先通过 `⌘Q` 或菜单栏退出正在运行的旧版 GCM（含常驻菜单栏），再拖入覆盖并打开新版，避免单实例锁唤醒旧进程并退出新进程。若从 `v1.1.9` 或更早版本升级，建议先备份 `~/Library/Application Support/com.ghost233.ghostcontainermanager/directory-registry.json` 与 `image-deletion-audit.sqlite3`（新版本首次写入后旧版将无法读取）；`v1.1.9` 遗留目录若显示「目录身份待核实」，可在「管理目录」点击「移除登记」后重新登记。

## MCP 快速开始

应用启动后默认开启内置 MCP server（可在「设置 → MCP 服务」关闭或改端口）：

- **入口与工具**：协议面只注册 3 个入口工具（`gcm_help`、`gcm_query`、`gcm_call`），共提供 124 个业务工具（9 个域）。只读工具优先经 `gcm_query` 调用（服务端强制校验 `readOnlyHint == true`），写与破坏性工具经 `gcm_call` 调用（`gcm_call` 对全部工具保持兼容）。
- **Streamable HTTP**：默认监听 `http://127.0.0.1:35731/mcp`。
- **端点发现文件**：启动后原子写入 `~/Library/Application Support/com.ghost233.ghostcontainermanager/mcp-endpoint.json`（含 `url`、`port`、`pid`、`version`），退出时按 `pid` 清理。
- **stdio 瘦代理**：供仅支持 stdio 的宿主使用，自动读取 `mcp-endpoint.json`（也可用 `--port` 或 `--endpoint-file` 覆盖；发布版 `.app` 同时内置 `Contents/MacOS/gcm-mcp-proxy`，`v1.2.2` 起遇到 `404` 会话失效或应用重启时自动恢复）：
  ```sh
  dart run lib/mcp/stdio_proxy.dart
  ```
- **安全默认**：携带任意 `Origin` 头的 HTTP 请求默认返回 `403`（不做任意回环 `Origin` 反射）；仅放行回环 `Host` 头；`kubernetes_resource_get` 默认脱敏 `Secret` 的 `data`/`stringData`，`v1.2.2` 起 `gcm_query` 拒绝 `includeSecretData: true`（读取明文须改用 `gcm_call`）。

## 本地构建与测试

本仓库固定 Flutter **3.47.7**、Dart **3.13.5**，MacLauncher SDK 固定完整 Git 提交。

```sh
export GCM_FLUTTER_SDK="$HOME/flutter"
export GCM_TEST_PYTHON="$(command -v python3.14)"
./scripts/test-host.sh prepare
./scripts/test-host.sh check
```

依赖或 `pubspec.lock` 变化后需重新运行 `./scripts/test-host.sh prepare`。常用定点命令：

```sh
./scripts/test-host.sh test test/mcp/docs_consistency_test.dart
FLUTTER_MACOS_ARM64_ONLY=true "$GCM_FLUTTER_SDK/bin/flutter" build macos --release --no-pub
```

## 文档索引

- [术语表](GLOSSARY.md)
- [项目范围](docs/project-scope.md)
- [设计基线](docs/design.md)与[UI 信息架构](docs/spec/ui-ia.md)
- [后端架构](docs/spec/architecture.md)
- [MCP 接入指南](docs/agents/mcp.md)与[MCP 工具契约](docs/spec/mcp-tools.md)
- [项目工作流与资源清理](docs/spec/project-workflow.md)
- [工程规范](docs/engineering.md)与[发布流程](docs/agents/release.md)

# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

本版本围绕 `v1.2.1` 发布后审计结果进行稳定性、安全与生命周期加固：

### 稳定性与安全加固

- 修复 Docker 轮询退化为 `0ms` 的忙轮询问题。
- 加固 `container_create` 参数注入防护。
- 修复 SQLite 事务失败后的 `ROLLBACK` 回滚处理。
- 启动首检报错现支持直接重试，避免卡在初始失败状态。
- 补齐普通 `local` 卷删除支持，并完善多项 `prune` 保护，避免受保护或保留资源被误清理。
- 补齐 GUI 启动环境 `PATH` 中的 `~/.orbstack/bin` 与 `Docker.app` 路径，并修复 `buildx prune` 输出解析。

### Kubernetes 与资源回收

- 补齐 Kubernetes 8 种新增资源的登记跟踪，修复失联命名空间清理损坏问题。
- 支持在桌面 UI 中直接批准 Kubernetes 工作区释放候选。

### MCP 服务与代理

- 加固 MCP HTTP 异常处理与后端鉴权校验。
- `gcm_query` 拒绝 `kubernetes_resource_get(includeSecretData: true)` 读取明文 `Secret`，读取明文须改用 `gcm_call`。
- `gcm-mcp-proxy` 在遇到 `404` 会话失效或应用重启时自动恢复会话。

### 桌面界面与 macOS 集成

- 修复跨页面刷新同步与 `Cmd+R` 刷新问题。
- 修复关闭主窗口后轮询未停止的问题，并同步处理应用隐藏/显示状态与通知观察者释放。
- 恢复经由 `MacLauncherBridge` 或单实例锁唤醒主窗口时的可靠前台激活。
- 应用通过 `⌘Q` 退出时按 `pid` 校验并清理 `mcp-endpoint.json`，防止残留过期端点文件。
- 修复多项 UI 生命周期问题。

## 安装与升级

- **全新安装**：下载 `GhostContainerManager-{{VERSION}}.dmg`，打开后将 `Ghost Container Manager.app` 拖入 `Applications`。
- **从旧版升级**：若本机正在运行旧版 GCM（含常驻菜单栏），请先通过 `⌘Q` 或菜单栏退出旧版，再将新版拖入 `Applications` 覆盖原应用并打开（单实例锁会唤醒旧进程并退出新进程）。
- **从 `v1.1.9` 或更早版本升级**：升级前建议先备份 `~/Library/Application Support/com.ghost233.ghostcontainermanager/directory-registry.json` 与 `image-deletion-audit.sqlite3`（新版本首次写入后旧版将无法读取）。`v1.1.9` 遗留目录若显示「目录身份待核实」，可在「管理目录」点击「移除登记」后重新登记。

运行环境要求 macOS 26 或更新版本（Apple Silicon），以及已安装的 Docker 兼容端点。

## 首次打开

当前打包流程未配置 Apple 开发者证书签名和公证。首次在 macOS 26 上打开时：

1. 在访达或「应用程序」中双击 `Ghost Container Manager.app`。
2. 若系统提示无法打开，点击「完成」。
3. 打开「系统设置 → 隐私与安全性 → 仍要打开」，按提示确认即可启动。

## 连接说明

- **Docker**：沿用当前 Docker context、`DOCKER_HOST`、TLS 与凭据配置，不绑定底层引擎。引擎启停与数据目录由引擎自身管理。
- **Kubernetes**：面向本机测试，支持已核实身份的回环集群（`127.0.0.1`、`localhost`、`::1`）、多文件 `KUBECONFIG` 与 Bearer token。

## 完整性

同一 Release 提供 `manifest.json` 和 `SHA256SUMS`。下载到同一目录后运行 `shasum -a 256 -c SHA256SUMS`。

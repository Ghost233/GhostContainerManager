# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

本版本合并收口 `v1.2.2` 审计延后的 P2/P3 边界加固、Kubernetes 10 类资源工作区释放扩展及 MCP 单 `HttpServer` 重构（`container_cp` / `container_create` 保持现有放开策略不变）：

### MCP 服务单服务器重构

- 将 `GcmMcpServer` 由双 `HttpServer`（前端 + 后端 `127.0.0.1:0` 代理 + `x-gcm-internal-auth`）重构为单 `HttpServer` 直连 `StreamableHTTPServerTransport`，减少第二个回环监听端口。
- 保留并加固全部 `Host` / `Origin` / CORS、重复单值头、`Connection` hop-by-hop、原始路径、4 MiB 请求体、30s 读取超时、64 并发会话上限、并发 `stop()` 收敛与异常隔离门禁；修复 `buildServer()` 同步抛错时可能泄漏会话槽位的问题。

### Kubernetes 与目录登记

- 将其余 8 类已支持资源（`ConfigMap`、`Secret`、`PersistentVolumeClaim`、`Ingress`、`StatefulSet`、`DaemonSet`、`CronJob`、`HorizontalPodAutoscaler`）接入工作区释放与暂停/恢复链路（补齐 `suspendCronJob` / `resumeCronJob` 动作标签与 `dependsOn` / 阶段排序）；`PVC` 与带 `volumeClaimTemplates` 等不安全存储的 `StatefulSet` 保持 fail-closed 保留；当受管 `Service` 或工作负载被保留时，关联 `Ingress` / `HPA` 与 TLS `Secret` 同步保留；`Secret` 快照同步剥离 `data`、`stringData` 与 `kubectl.kubernetes.io/last-applied-configuration`。
- `DirectoryRegistry.unregisterDirectory` 新增非阻塞 Compose 项目锁、Kubernetes 命名空间锁与工作区锁检查（含持久化命名空间名与清理记录回填）。
- 将 `forceUnverifiedLegacy` 透传至 MCP `directory_unregister` 与桌面「管理目录」页面（仅在旧版 `v1.1.9` 未核实未完成意图冲突时弹出二次确认弹窗，已核实意图仍阻止，绝不删除磁盘或运行时对象）。
- 本机未配置任何 Kubernetes（`KUBECONFIG` 未设置、默认 kubeconfig 不存在且无已登记命名空间）时不再误把 Docker 镜像全部标为 `kubernetesImageInventoryIncomplete`；目录不可读（`EACCES`/`ELOOP`）、空白 `KUBECONFIG`、损坏配置或存在已登记命名空间时仍保持 fail-closed。

### Docker 服务

- `ImageService.pruneImages(all: true)` 跳过被运行中且 `AutoRemove: false` 的 Docker 容器引用的镜像（绝不跳过 `kubernetesPodImageId` 或已停止容器，也不跳过 `system prune -a` 的窗口期）。
- `NetworkService.deleteNetwork` 改用经 `inspect` 解析的 `nativeId` 执行删除，缩小同名重建竞态窗口。
- `ComposeService.downProject(path:, removeVolumes: true)` 通过 `#gcmHeldComposeProject` 作用域跳过自身持有的 Compose 锁 `operationPending`，仍保留对未完成意图、待删除记录及其他项目锁的拦截。

### 桌面界面与 macOS 集成

- 跨侧栏路由切换或窗口隐藏时通过 `TickerMode` 暂停离屏 `ContainerLogTab` 日志流与 `_StatsChartsCard` 统计流（容器停止时清空旧读数）。
- `CallbackShortcuts` 中的 `Escape` 改为 `EscapeShortcut`（`includeRepeats: false`），在中文等 IME 组合输入期间返回 `KeyEventResult.ignored` 透传给输入法。
- `AppDelegate.removeEndpointFileIfOwned` 改用 `openat(..., O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` + `fstat` + `fstatat(AT_SYMLINK_NOFOLLOW)` dev/ino 校验 + `unlinkat`，消除符号链接跟随与 TOCTOU 风险。

## 安装与升级

- **全新安装**：下载 `GhostContainerManager-{{VERSION}}.dmg`，打开后将 `Ghost Container Manager.app` 拖入 `Applications`。
- **从旧版升级**：若本机正在运行旧版 GCM（含常驻菜单栏），请先通过 `⌘Q` 或菜单栏退出旧版，再将新版拖入 `Applications` 覆盖原应用并打开（单实例锁会唤醒旧进程并退出新进程）。
- **从 `v1.2.3` 或更早版本升级**：若在 `v1.2.4` 中登记或重新登记 Kubernetes 命名空间（或在已有命名空间首次启动服务/运行测试），`directory-registry.json` 会写入新增可选字段 `kubernetesNamespaceNames`，之后回退 `v1.2.3` 将无法读取该文件；未登记 Kubernetes 命名空间时不写入。建议升级前先备份 `~/Library/Application Support/com.ghost233.ghostcontainermanager/directory-registry.json` 与 `image-deletion-audit.sqlite3`。
- **从 `v1.1.9` 或更早版本升级**：升级前建议先备份上述两份文件（新版本首次写入后旧版将无法读取）。`v1.1.9` 遗留目录若显示「目录身份待核实」，可在「管理目录」点击「移除登记」后重新登记。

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

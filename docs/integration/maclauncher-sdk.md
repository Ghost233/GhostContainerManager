# MacLauncher SDK 接入

根 `pubspec.yaml` 与 `pubspec.lock` 固定 SDK 提交 `268f88ef5ff47dbafe88200d5cddd090983ad313`，包路径为 `packages/maclauncher_sdk`。当前固定版本已支持窗口与版本回调，本次接入不升级依赖。

## 能力与边界

项目身份为 `com.ghost233.ghostcontainermanager`。`MacLauncherBridge` 只将显式选择接入的长期容器注册为服务，启动、重启、状态和日志都复用 `ContainerService`。

### 长期服务登记契约

- 不再按任意 `com.ghost233.*` 标签或容器存在自动导出。长期容器服务必须在其现有 Docker 或 Compose 配置中显式加入标准 opt-in label `com.ghost233.launcher.service=true`（例如 `docker run --label com.ghost233.launcher.service=true …` 或 Compose 服务的 `labels`）；GCM 不新增另一份选择配置或存储。
- 登记只依据当前容器配置。首次连接、SDK 重连和容器快照更新使用同一规则：去掉标签（或在重建的 Compose 配置中不再保留）即退出，下一次快照同步后注销；加回标签后重新登记。已停止但配置仍保留 opt-in 标签的长期容器照常登记，可经 Launcher 启动。
- 即使带 opt-in 标签，也不登记 Kubernetes 管理的容器（`io.kubernetes.pod.uid`、`io.kubernetes.pod.namespace` 或 `io.kubernetes.docker.type` 标签，包括同一 Pod 中被替换的旧容器）和 Compose 一次性任务（`com.docker.compose.oneoff=true`，如 `compose run` 产生的容器）。长期 Compose 服务可显式带标签接入。
- 服务 ID `gcm-mcp` 始终保留给应用 MCP 监听器。容器名或容器 ID 为 `gcm-mcp` 的容器不会覆盖该服务；未启用 MCP 时这类容器也不会作为容器服务导出。
- Docker 离线时 MCP 服务和 App 回调仍可用；恢复后的容器快照按同一规则登记合法服务。

独立服务 `gcm-mcp`（GCM MCP）复用应用的 MCP 设置与监听器。应用已关联后，在 Launcher 中开启该服务的「登录启动」，Launcher 下次启动会在需要时拉起 GCM 并请求启动 MCP。服务仅提供启动和状态，端口绑定失败会返回给 Launcher。GCM 设置中的 MCP 开关关闭时，Launcher 启动请求会提示先启用 MCP。

应用级注册两个回调：

- `onOpenWindow`：调用同一原生窗口入口，恢复普通激活策略、Dock 图标并显示主窗口。菜单栏操作、Finder 重开和 Launcher 打开窗口使用相同行为。
- `onVersionStatus`：调用 `AppUpdateService` 查询本项目 GitHub 最新正式 Release，返回当前版本、最新版本、是否可更新、匹配版本的 DMG 地址和 SHA-256。优先使用资产 digest，缺失时读取版本、文件名和大小一致的 manifest。失败回报 failure 与原始原因，不伪造“没有更新”。并发查询复用在途请求，失败后可重试。

下载与打开更新包由 Launcher 完成，安装沿用 Launcher 的用户手动替换流程。SDK 本身不下载、不替换应用，也不发布版本。本地试用包尚未发布的变更不会成为 Release 更新；开发构建没有可比较版本时如实返回查询失败。

菜单栏由本应用维护；本次不注册入口接管回调。关闭主窗口隐藏 Dock，保留菜单栏恢复入口；重新打开时恢复用户原有菜单栏显示设置。关闭窗口、SDK 断连、应用退出与业务容器停止分别处理。

## 验证

更新源解析、版本比较、清单一致性、失败与并发重试由单元测试覆盖；SDK 窗口和版本回调由接入测试覆盖。真实 AppKit 测试验证关闭窗口后 Dock 隐藏、菜单栏保留，以及重新打开恢复。Launcher 未运行或未批准关联时，应用继续独立运行，SDK 保持原有重试策略。

SDK 契约见固定提交中的 `AppCallbacks`、`VersionStatus`；Launcher 下载与安装边界见其 `docs/adr/0002-updates-stop-at-the-door.md`。

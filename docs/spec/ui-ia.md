# UI 信息架构与页面清单

更新日期：2026-12-18（v1.2.1）。本文记录 Ghost Container Manager（GCM）桌面端的导航结构、页面职责、详情标签页与交互不变量。视觉 token 与组件规范见 [设计基线](../design.md)。

## 导航与路由（11 个 `GcmRoute`）

主窗口采用三列/两列响应式工作台（`AppShell`，`lib/app/app_shell.dart`）：左侧为可折叠、可拖宽的分组侧栏（默认宽 192 pt，可调 160–280 pt，窗口窄于 720 pt 时自动切为 56 pt 图标栏），右侧为主内容区（内容宽低于 690 pt 时逐级切换列表与详情）。

侧栏共 11 个 `GcmRoute` 路由，按四组排列：

| 分组 | 侧栏项 | 路由枚举 | 职责摘要 |
| --- | --- | --- | --- |
| 工作区 | 管理目录 | `GcmRoute.directories` | 目录登记/移除、资源与依赖、构建/镜像、单目录回收与记录 |
| 工作区 | 资源回收 | `GcmRoute.reclamation` | 全局 A 级自动回收开关、多目录盘点与跨目录 A 级批量回收 |
| Docker | 容器 | `GcmRoute.containers` | 默认首页；侧栏带运行中容器计数徽章 |
| Docker | Compose 项目 | `GcmRoute.compose` | 标准 Compose 项目聚合、启停、配置、事件与后台任务 |
| Docker | 镜像 | `GcmRoute.images` | 镜像列表、拉取、构建、打标、推送、导入导出与清理 |
| Docker | 数据卷与挂载 | `GcmRoute.mounts` | 跨容器挂载聚合与命名卷创建、检查、删除/清理 |
| Docker | 网络 | `GcmRoute.networks` | 网络列表、自定义网络创建/删除、容器接入/断开 |
| Kubernetes | Kubernetes | `GcmRoute.kubernetes` | 已核实本机回环集群的命名空间、资源、工作区测试与联测 |
| 系统 | 运行时 | `GcmRoute.runtime` | Docker 连接、引擎信息、磁盘占用与本地镜像仓库 |
| 系统 | MCP | `GcmRoute.mcp` | 复用设置页，将「MCP 服务」与「最近调用」置顶 |
| 系统 | 设置 | `GcmRoute.settings` | 通用、资源回收、MCP 服务、最近调用、Docker 连接与关于 |

### 明确不设的页面

- **无独立概览仪表盘**：默认首页为「容器」；Docker 就绪态与 MCP 运行态通过侧栏底部状态条直接展示，点击分别跳转到「运行时」与「MCP」。
- **无独立构建历史页**：Dockerfile 构建、推送与失败日志查看统一收口在「管理目录 → 构建/镜像」标签内。

## `Cmd+K` 快速跳转与全局快捷键

侧栏顶部提供快速跳转入口，也可在窗口任意非模态位置按 `⌘K` 打开 `QuickJumpPalette`（`lib/app/quick_jump_palette.dart`）：

- **检索范围**：全部 11 个页面（支持中文标签、路由 ID 与中英文关键词）、已登记管理目录、运行中容器（目录与容器在打开面板时惰性拉取）。
- **键盘操作**：`↑` / `↓` 切换选中项、`Enter` 跳转、`Esc` 或再次 `⌘K` 关闭。

`AppShell` 注册的全局快捷键：

| 快捷键 | 行为 |
| --- | --- |
| `⌘K` | 打开/关闭快速跳转面板 |
| `⌘,` | 跳转到「设置」 |
| `⌘R` | 刷新当前页面 |
| `⌥⌘S` | 折叠/展开侧栏 |
| `⌘1`–`⌘9` | 按 `GcmRoute.values` 顺序切换前 9 个路由 |

## `ResourceBrowser` 分组顺序

镜像、数据卷与挂载、网络等资源页使用共享 `ResourceBrowser`（`lib/features/resource_browser.dart`）。主分组顺序固定为：

1. `builtin`（内置资源），**默认折叠**
2. `inUse`（使用中）
3. `retained`（已保留）
4. `pending`（待确认）
5. `reclaimable`（可回收）

输入搜索条件过滤时，命中项所在分组自动展开；非过滤态下折叠分组保留数量与待核实计数。

## 管理目录与资源回收

### 管理目录（`ManagementDirectoriesPage`）

原 `ProjectsPage` 的按项目构建、镜像列表与失败日志能力已合并进「管理目录」（`lib/features/projects/management_directories_page.dart`）：

- **目录登记与移除**：提供「登记管理目录」与「移除登记」。两者均为纯元数据操作：不修改磁盘文件，绝不删除任何 Docker/Kubernetes 对象，也**不手动认领未关联的历史资源**。
- **详情标签（按能力展示）**：
  - `概览`：资源统计、清理策略摘要、项目构建与镜像入口（未初始化时提供创建 `ghostcontainer.toml` 的按钮）、最近回收活动。
  - `资源`：目录可用时显示，列出归属该目录的资源。
  - `依赖`：读取同一套只读回收检查，展示引用关系、保护原因与无法检查的条目。
  - `构建/镜像`：目录可用且检测到 `ghostcontainer.toml` 或 `Dockerfile` 时显示，承载镜像构建、推送、删除本地副本与失败日志查看。
  - `回收`：单目录 A/B/C 级预览、审批与执行入口。
  - `记录`：合并展示该目录的回收与审计回执。
- **启动盘点**：保留「启动盘点」弹窗入口，展示本次应用启动后的内存盘点快照。

### 资源回收（`ReclamationPage`）

独立「资源回收」页提供全局 A 级自动回收开关、受控并发（并发 3）渐进式目录盘点、跨目录 A 级批量勾选与批准、单目录快捷操作（历史/工作区/暂停/深度）与统一回收记录。

- **A/B/C 隔离**：跨目录批量仅限 A 级；B 级（工作区释放/暂停/恢复）与 C 级（逐卷深度清理）均为单目录操作，C 级须逐卷二次确认。
- **暂停状态**：`_pausedWorkspaces` 仅保存在内存中，不跨重启持久化；应用重启后须按当前配置重新启动服务。

## 资源详情标签页（`DetailTabScaffold`）

各资源页详情统一使用 `DetailTabScaffold`（`lib/features/resource_browser.dart`），并按能力动态隐藏不支持的标签：

| 页面 | 标签页 | 能力门控说明 |
| --- | --- | --- |
| 容器 | `概览`、`统计`、`日志`、`终端`、`挂载`、`Inspect` | Kubernetes 托管容器隐藏 `终端` 标签，引导至 Kubernetes 页 |
| Compose 项目 | `概览`、`服务`、`日志`、`配置`、`事件`、`任务` | 仅在核实当前登记管理目录后开放目录释放预览 |
| 镜像 | `信息`、`标签/层`、`引用关系`、`审计` | 删除与清理受跨项目 `keep` 保护 |
| 数据卷与挂载 | `信息`、`引用与保护` | 命名卷删除前检查 `builtin`/`inUse`/`retained` 保护 |
| 网络 | `信息`、`关联容器`、`引用与保护` | 始终禁止删除 `bridge`/`host`/`none` 内建网络 |
| Kubernetes | 按对象类型组合 | 命名空间：`概览`、`事件`；工作负载（Deployment/ReplicaSet/Job/StatefulSet/DaemonSet/CronJob）：`概览`、`实例`、`事件`、`YAML/详情`；Pod：`概览`、`日志`、`事件`、`YAML/详情`；其他资源：`概览`、`事件`、`YAML/详情`；Pod 内非 sandbox 容器实例：`概览`、`日志`、`事件` |

## 系统页：运行时、设置与 MCP

### 运行时（`RuntimePage`）

按单列（最大宽 640 pt）展示四张卡片：

- **Docker 连接**：带文字的连接状态、CLI/Engine 版本、CLI 路径、资源计数与重新检查操作。
- **环境与引擎**：当前 context、Compose 插件版本、OS/架构、CPU、内存与存储驱动。
- **磁盘占用**：镜像、容器、数据卷与构建缓存占用摘要与手动刷新。
- **本地镜像仓库**：本机 `127.0.0.1` registry 状态、端口与启停操作。

### 设置与 MCP（`SettingsPage`）

「设置」与「MCP」共用 `SettingsPage`（「MCP」路由将「MCP 服务」与「最近调用」置于顶部）：

- **通用**：外观与侧栏/菜单栏图标开关，并附只读窗口关闭说明：“关闭主窗口时会保留在 macOS 菜单栏运行；如需完全退出，请从菜单栏选择退出或按 ⌘Q。”
- **资源回收**：全局 A 级自动回收开关及读取/保存失败就地提示。
- **MCP 服务**：内置 MCP server 开关、监听端口（默认 `35731`）、运行状态、端点 `CopyValue`、「复制端点 URL」与「复制 Claude/Codex 配置」。
- **最近调用**：展示近期 MCP 业务工具调用记录（工具名、成败与耗时）。
- **Docker 连接**：说明沿用当前 context、`DOCKER_HOST` 与 TLS 配置。
- **关于**：应用版本与基础信息。

## 交互与安全不变量

- 所有破坏性或变更确认对话框的默认焦点（`autofocus: true`）位于「取消」。
- `MaskedValue` 默认打码展示敏感值，不在 `Key` 中存放明文。
- 页面列表与详情在 UI 或 MCP 写操作成功后经 `ResourceChangeBus` 触发刷新；各数据页保持空、加载、内容、失败四态。
- 业务层不引入 Session ID、Goal ID、task GUID 或心跳租约。

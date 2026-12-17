# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

### 稳定性、安全与本机 Kubernetes

- MCP HTTP 服务默认拒绝携带任意 `Origin` 头的请求，返回 `403`。
- 修复 A3 回收边界与普通容器 `docker stop` 边界，无 rollout URL 标签的普通容器不再按发布实例处理。
- 修复多处死锁与性能问题，并引入 `ResourceChangeBus` 同步跨页面资源状态。
- 本机 Kubernetes 支持所有已核实身份的回环集群（`127.0.0.1`、`localhost`、`::1`），不再局限于 OrbStack，同时支持多文件 `KUBECONFIG` 与 Bearer token。

### MCP 能力扩展

- 新增只读入口 `gcm_query`，服务端强制校验 `readOnlyHint == true`；既有 `gcm_call` 保持兼容。
- 业务工具增至 124 个，覆盖 Docker、Compose、System、Directory 与 Kubernetes 共 9 个域。
- 读取 Kubernetes `Secret` 时默认脱敏，隐藏 `data` 与 `stringData` 明文（需显式开启才返回）。
- 补全 `system_df` 分项统计，以及 `container_create` 的端口映射与挂载 schema。
- 正式发布包内嵌独立 `gcm-mcp-proxy` 二进制（`Contents/MacOS/gcm-mcp-proxy`，arm64），供 stdio 客户端直接调用。

### 桌面界面与功能

- 将 `ProjectsPage` 收口至「管理目录」，支持目录登记与仅删除元数据的移除登记。
- 拆分清理预览弹窗，新增跨目录 A 级批量回收；C 级持久卷仍需逐卷确认。
- 补齐容器、镜像、卷、网络、Compose 与 Kubernetes 的详情标签页及写操作。
- 新增 `Cmd+K` 快速跳转面板，增强「运行时」与「设置」页面，并调整贴近 OrbStack 的界面细节。

### 工程与文档

- 新增 CI 门禁与发布前测试门禁，检查格式、静态分析、完整测试（含 `verify_flutter_test_result.py` 校验）、Shell 语法与发布脚本测试。
- 更新 macOS 26 Gatekeeper 首次打开说明，替换已失效的右键打开步骤。
- 同步文档并新增 MCP 目录一致性测试，保证文档与注册表一致。
- 统一命令参数解析（argv）实现，消除多处重复解析逻辑。

## 安装与升级

- **全新安装**：下载 `GhostContainerManager-{{VERSION}}.dmg`，打开后将 `Ghost Container Manager.app` 拖入 `Applications`。
- **从旧版升级**：退出正在运行的旧版应用，按上述步骤将新版拖入 `Applications` 覆盖原应用。如计划回退到不支持当前 Kubernetes 登记格式的旧版，升级前请先备份本地登记数据。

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

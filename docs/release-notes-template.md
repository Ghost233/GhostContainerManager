# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

- MCP 支持查看 Compose 生效配置，按服务启动、重建、执行命令和读取日志，并查看容器健康状态与近期事件。
- 一次性 Compose 任务保留真实退出码和两路输出，支持后台查询、等待和取消。显式留存的容器可先收集产物，再按管理目录预览并批准清理。
- 镜像保留按 Docker 镜像 ID 生效，保护同一镜像的现有引用，并将删除结果记录到可查询的审计中。容器操作接受 Docker 列出的长标识。
- 项目脚本可复用 GCM 的 MCP 客户端，读取工具目录、结构化结果、业务退出码和清理审批计划。

## 安装

下载本 Release 的 `GhostContainerManager-{{VERSION}}.dmg`，打开后将应用拖入 Applications。

运行环境为 macOS 26 或更新版本、Apple Silicon，以及已安装的 Docker 兼容端点。

当前打包流程未配置开发者证书签名和公证。正式分发方式以本次发布说明为准。

## Docker 连接

沿用当前 Docker context、DOCKER_HOST、TLS 和凭据配置，不绑定底层引擎。引擎启停与数据目录由引擎自身管理。

## 完整性

同一 Release 提供 `manifest.json` 和 `SHA256SUMS`。下载到同一目录后运行 `shasum -a 256 -c SHA256SUMS`。

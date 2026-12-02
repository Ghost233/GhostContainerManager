# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

- 重复打开应用时，恢复已运行实例的窗口，并继续使用它的 MCP 连接和后台任务。
- 同时启动时，只允许一个实例初始化窗口和 MCP 服务。

## 安装

下载本 Release 的 `GhostContainerManager-{{VERSION}}.dmg`，打开后将应用拖入 Applications。

运行环境为 macOS 26 或更新版本、Apple Silicon，以及已安装的 Docker 兼容端点。

当前打包流程未配置开发者证书签名和公证。正式分发方式以本次发布说明为准。

## Docker 连接

沿用当前 Docker context、DOCKER_HOST、TLS 和凭据配置，不绑定底层引擎。引擎启停与数据目录由引擎自身管理。

## 完整性

同一 Release 提供 `manifest.json` 和 `SHA256SUMS`。下载到同一目录后运行 `shasum -a 256 -c SHA256SUMS`。

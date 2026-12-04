# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

- 新增本机 Kubernetes 资源页面，按命名空间查看 Pod、Service 和原生工作负载层级，支持搜索和详情。
- 工作区可关联本机测试命名空间、启动服务，并运行、取消和查看 Kubernetes Job 的状态与原生日志。
- 测试结果按工作区保留和回收；清理前核对目标、对象身份及归属，并保护公共服务和持久卷。
- 支持登记公共命名空间和绑定联测服务，查看各项目服务是否具备就绪端点。
- 改善资源列表的键盘焦点、展开状态提示及深色主题状态色。

## 安装

下载本 Release 的 `GhostContainerManager-{{VERSION}}.dmg`，打开后将应用拖入 Applications。

运行环境为 macOS 26 或更新版本、Apple Silicon，以及已安装的 Docker 兼容端点。

当前打包流程未配置开发者证书签名和公证。正式分发方式以本次发布说明为准。

## Docker 连接

沿用当前 Docker context、DOCKER_HOST、TLS 和凭据配置，不绑定底层引擎。引擎启停与数据目录由引擎自身管理。

Kubernetes 功能面向本机测试，当前版本使用本机 OrbStack Kubernetes，并核实实际集群身份。

新增的 Kubernetes 归属、测试和公共区登记会使用新版记录格式。回退旧版前，请先备份登记数据并确认旧版支持现有记录。

## 完整性

同一 Release 提供 `manifest.json` 和 `SHA256SUMS`。下载到同一目录后运行 `shasum -a 256 -c SHA256SUMS`。

# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

- 新增按管理目录预览和回收资源的入口。历史清理、释放运行环境和持久卷深度清理分别审批，删除卷前须逐卷确认。
- Compose 单次任务支持取消、保留及取回产物。Kubernetes 固定 Preview 换版会核实服务接管和旧实例排空，失败时尝试恢复原版本。
- 改进大规模容器与镜像清单的读取，区分引用不完整、未登记的 Compose 来源和运行时错误。
- 旧镜像仅在替换和引用证据完整时自动移除。共享引擎存在未登记的 Compose 项目时，GCM 会保留旧镜像并报告原因。

## 安装

下载本 Release 的 `GhostContainerManager-{{VERSION}}.dmg`，打开后将应用拖入 Applications。

运行环境为 macOS 26 或更新版本、Apple Silicon，以及已安装的 Docker 兼容端点。

当前打包流程未配置开发者证书签名和公证。正式分发方式以本次发布说明为准。

## Docker 连接

沿用当前 Docker context、DOCKER_HOST、TLS 和凭据配置，不绑定底层引擎。引擎启停与数据目录由引擎自身管理。

Kubernetes 功能面向本机测试，当前版本使用本机 OrbStack Kubernetes，并核实实际集群身份。

Kubernetes 归属、测试和公共区登记使用新版记录格式。回退到不支持该格式的版本前，请先备份登记数据。

## 完整性

同一 Release 提供 `manifest.json` 和 `SHA256SUMS`。下载到同一目录后运行 `shasum -a 256 -c SHA256SUMS`。

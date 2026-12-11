# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

- 删除镜像与获批项目清理时，由 Docker 在删除时检查实际容器引用，省去针对每张镜像的全量容器扫描。Docker 拒绝删除时保留原始冲突说明。
- 保留镜像身份、项目归属、登记依赖、`keep` 与删除审计。使用标签删除时，Docker 可以只移除对应标签。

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

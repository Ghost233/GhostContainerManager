# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

- GCM 的 MCP 握手和相关工具说明新增本机 Kubernetes 测试收尾指引。Agent 启动时记录本次资源，任务成功、失败或取消后核对测试轮次与服务，收集所需日志并报告保留、已回收和待处理的对象。
- 工具说明明确了未就绪的当前 Pod、停止测试服务的授权与归属核对，以及仍在处理的回收状态。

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

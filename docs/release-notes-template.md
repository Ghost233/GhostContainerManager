# Ghost Container Manager {{VERSION}}

发布 tag：`{{TAG}}`。

## 更新内容

本版本为 `v1.2.2` 的补丁发布，修复 Docker CLI 在 `missingkey=error` 模式下省略可选字段时的 `inspect --format` 模板报错：

- 修复 `docker image inspect --format` 在镜像 `Config` 省略 `Labels`（或 `Config` 缺失）时触发 `map has no entry for key "Labels"`，导致 `image_list`、桌面「镜像」页、`project_list` 及 `resource_protection_list(kind: "image")` 失败的问题。
- 同步将 `ComposeService` 与 `docker_deep_cleanup` 中两处 `docker container inspect --format` 字段读取改为 `index` / `with` 安全写法，避免省略 `Config`、`Labels`、`State` 或 `Mounts` 时触发模板错误（`Mounts` 缺失仍保持 fail-closed 拒绝）。

## 安装与升级

- **全新安装**：下载 `GhostContainerManager-{{VERSION}}.dmg`，打开后将 `Ghost Container Manager.app` 拖入 `Applications`。
- **从旧版升级**：若本机正在运行旧版 GCM（含常驻菜单栏），请先通过 `⌘Q` 或菜单栏退出旧版，再将新版拖入 `Applications` 覆盖原应用并打开（单实例锁会唤醒旧进程并退出新进程）。
- **从 `v1.1.9` 或更早版本升级**：升级前建议先备份 `~/Library/Application Support/com.ghost233.ghostcontainermanager/directory-registry.json` 与 `image-deletion-audit.sqlite3`（新版本首次写入后旧版将无法读取）。`v1.1.9` 遗留目录若显示「目录身份待核实」，可在「管理目录」点击「移除登记」后重新登记。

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

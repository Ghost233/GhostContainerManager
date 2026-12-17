# 项目范围

GCM 管理 Docker 兼容端点。桌面 UI、MCP 和 MacLauncher 使用同一服务层；后端通过标准 Docker CLI 访问当前 context、`DOCKER_HOST`、TLS 与认证配置，标准 Docker Compose 负责项目编排。

- 不绑定引擎品牌；不自动切换 context，不接管引擎的安装、启停、内核或数据目录。
- 项目工作区维护其使用的 Compose 和 Kubernetes 服务、测试任务运行配置；GCM 以项目配置为运行依据，直接 CLI/MCP 调用的有效参数应与配置一致。
- 工具链、依赖镜像和编译缓存按输入复用。SDK 提前下载、校验和准备，最终组装及启动不下载 SDK。
- 临时测试数据留在容器内；必要持久化或输入输出交换才挂载宿主目录。Docker 管理的持久依赖卷不作为临时测试目录。
- 项目记录资源归属、依赖、替代和保留要求。创建替代资源不强制停止旧服务；清理先返回计划，由 agent 确认范围，执行时复核身份和引用。
- 应用退出、客户端断连与资源删除分别处理。只有真实实现和验证后才声明对应能力。

应用平台基线为 macOS 26、arm64。本机测试覆盖当前 Mac 的容器环境和 Kubernetes 环境，包括本机虚拟化提供的环境。

Kubernetes 操作面向所有已核实的本机回环集群（不限于单一发行版）：

- 支持读取 `KUBECONFIG`（冒号分隔的多文件按顺序合并）；未设置时依次回退到 `~/.kube/config` 与 `~/.orbstack/k8s/config.yml`。
- 当前 context 的 API 地址必须为 `https://`，且主机为 `127.0.0.1`、`localhost`、`::1` 或 `[::1]`，不含 userinfo、query、fragment 或非根路径；直连 API 并绕过系统代理。
- 必须提供 `certificate-authority-data` 或 `certificate-authority`（不信任系统根证书），认证支持客户端证书加私钥以及 Bearer `token` / `tokenFile`，并以 `kube-system` 命名空间 UID 核实目标身份。
- 拒绝远程主机、`insecure-skip-tls-verify: true`、`proxy-url`（代理）、`exec` 与 `auth-provider`。

Docker 仍按用户配置的兼容端点连接。远程主机不在本机验收范围内，不能把宿主机路径当作远程引擎的数据目录。

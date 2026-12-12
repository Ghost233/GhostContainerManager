# Kubernetes 固定 Preview 换版

复用 `kubernetes_workspace_services_start` 和桌面「启动工作区服务」。普通 Deployment 和 Service 清单沿用已有行为。固定 Preview 只更新已登记工作区里现有 Deployment 的一个容器镜像。工作区登记、Deployment UID、Service、其他角色、共享依赖和 `revisionHistoryLimit` 沿用原值。

## 项目清单

在本次要更新的 Deployment 的 `metadata.annotations` 中配置以下键。传入的其他 Deployment 和 Service 清单参与引用检查，只有被选定角色的镜像字段会写入。先用普通清单建立工作区和固定对象，再提交含换版注解的清单。

| 注解 | 用途 |
| --- | --- |
| `io.ghost233.gcm.rollout.mode` | `web` 或 `worker` |
| `io.ghost233.gcm.rollout.url` | 项目网关或 Worker 接管观察端点，使用 `http://127.0.0.1:端口/路径` |
| `io.ghost233.gcm.rollout.service` | `web` 专用，填写固定 Service 的原生名称 |
| `io.ghost233.gcm.rollout.container` | 多容器 Deployment 指定唯一容器名 |
| `io.ghost233.gcm.rollout.rollback-image` | 缺省保护回退点。项目明确允许回收时配置 `none`。原生 ReplicaSet、其他模板及镜像引用仍然独立生效 |

通过同一管理目录的 `project_build` 分别生成旧版和新版，为每版使用不同 `name`，例如 `preview-v1`、`preview-v2`。使用两个返回的镜像引用。旧完整镜像 ID 来自原生 Pod 状态与本机镜像清单中的唯一 ID 或 RepoDigest 对应关系。当前镜像必须是这个管理目录登记的构建。

探针接入正常的网关或 Worker 接管验收。普通请求返回实际服务 Pod 的 `podUid`。带 `X-GCM-Rollout-Probe` 请求头的请求返回 `podUid`、回显请求标记的 `marker` 和已经完成排空的 `drainedPodUids`。Pod UID 来自实际处理请求或接管工作的实例。网关需观察旧实例的在途工作排空，再报告对应 UID。固定 Web 另核对 Kubernetes EndpointSlice 的 Service 及 Pod 归属。

`previewRollout.status` 有 `verified`、`recovered`、`unverified` 三种。`imageHistory` 给出核实后的回收结果和保护原因。缺少探针、原生身份或回收证据时保留旧镜像。遇到写入响应丢失时先读回固定 Deployment、Pod 和流量状态，结果以能核实的证据为准。

## T10 实机验收入口

在获得目标所有者对隔离 Kubernetes 命名空间和本地 Docker 引擎的书面授权后，运行 `test/services/kubernetes_preview_rollout_live_test.dart`。普通测试运行会跳过该入口。

准备一个与日常工作负载隔离的命名空间，以及固定 Web Deployment 和 Service、另一个 Preview 角色和共享依赖。为命名空间、被测 Deployment 和固定 Service 加同值标签 `io.ghost233.gcm.fixture`，名称格式为 `gcm108-<唯一后缀>`。被测 Deployment 使用单副本、`revisionHistoryLimit: 0` 和项目自有可恢复的本地启动镜像。用真实网关承载普通请求、标记请求和排空证据。提供一个仅依赖已准备本地镜像、可在空构建上下文运行的 Dockerfile。

在工作树内准备绝对路径配置。以下值为字段示例，运行时填写批准目标的实际身份。

```json
{
  "kubeconfig": "/absolute/path/to/approved-kubeconfig",
  "context": "approved-local-context",
  "targetId": "actual-kube-system-uid",
  "namespace": "gcm108-rununique",
  "namespaceUid": "actual-fixture-namespace-uid",
  "imagePrefix": "gcm108-rununique",
  "dockerContext": "approved-local-context",
  "dockerEndpoint": "unix:///actual/socket/path",
  "deployment": "preview-web",
  "container": "app",
  "service": "preview-web",
  "gateway": "http://127.0.0.1:18080/preview-probe",
  "dockerfile": "/absolute/path/to/approved-Dockerfile",
  "protectedPaths": [
    "/apis/apps/v1/namespaces/gcm108-rununique/deployments/preview-worker",
    "/api/v1/namespaces/gcm108-rununique/services/shared-cache"
  ]
}
```

在受控 Flutter MCP 测试进程的环境中设置 `GCM108_LIVE_FIXTURE` 为上述配置的绝对路径，并设置 `GCM108_LIVE_WRITE_APPROVAL=isolated-preview-rollout-10-plus-100`。依次检查所用的 Flutter SDK、Kubernetes 目标和 Docker socket。用 Flutter MCP 的 `run_tests` 指定上述 Dart 文件。

记录写入 `.tooling/<命名空间>-t10.json`。基线发送 100 组固定负载普通和标记请求。前 10 轮中指定一轮中断真实标记响应连接并核对恢复，之后 100 轮逐轮核对新完整镜像 ID、新 Pod UID、服务及依赖身份、收敛后的孤儿和 ReplicaSet 历史。专属旧镜像在每轮验证原生 ID 已消失。逐项记录另一个角色和共享依赖的原始身份、配置及保留结果。测试前后读取同一引擎的磁盘数据，耗时和轮次随进度保存。

## 夹具收尾

正常结束恢复同 UID 且仍处于本次最后确认版本的固定 Deployment，等待原启动镜像及控制器收敛，再逐个复查本次创建的镜像身份和引用后移除。停止独立 MCP 客户端、HTTP 代理及服务。夹具所有者按批准清单核对外部网关、专用 Deployment、Service、Pod 和 ReplicaSet，可在确认各对象 UID 未漂移后移除本次新增对象。保留共享依赖和独立证据。

进程中断、权限变化或身份漂移时，先读取报告和工作树内夹具登记，核对原生目标、命名空间 UID、Deployment UID、generation 和当前镜像证据；无法核实时保留并报告。中断后发现孤儿或待核实项目仍属于验收缺口。

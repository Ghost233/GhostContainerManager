# 清理未运行资源后的复测（2026-11-16）

> 历史记录，仅描述 2026 年 11 月 16 日的测试环境与结论。源码链接指向当时的提交，本机日志路径仅供原环境复查。

## 结论

按本会话授权清理未运行容器、未使用镜像和无引用网络后，之前的默认网络地址池耗尽及 MCP 查询超时均未再出现。默认网络场景的真实容器检查 13 项通过，HTTP/stdio 查询链通过，按镜像内容 ID 核对的分页检查通过。本轮仅处理资源和运行复测，没有修改业务源码、同步分支或重新安装应用。

## 清理结果

| 资源 | 清理前 | 清理后 | 本轮删除 |
| --- | ---: | ---: | ---: |
| 容器 | 117（7 个运行中） | 7（全部运行中） | 110 个未运行容器 |
| 镜像内容 ID | 271 | 3（全部被运行中容器使用） | 268 |
| 网络 | 43 | 5 | 38 个无引用网络 |
| 数据卷 | 459 | 459 | 未执行数据卷删除 |

清理前共有 41 个全部停止的 Compose 项目。相关容器和无引用网络删除后，Docker Compose 项目列表为空；保留运行中任务使用的两个自定义网络以及 bridge、host、none 三个系统网络。Compose 配置文件、宿主挂载目录和数据卷不在本轮删除范围。

所有删除均针对快照中的具体资源，执行前重查状态和引用；没有使用强制删除，也没有停止运行中的任务。先删除了 261 个镜像内容 ID，随后补删 7 个去掉引用后仍存在的无标签内容，合计 268 个。最终未运行容器数和未使用镜像 ID 数均为 0。最终清理核对（`.tooling/cleanup-retest-20261116/final-verification.json`）。

清理期间同机任务重建了一个原本运行中的 Redis 容器，匿名卷随之替换。旧容器属于本轮明确排除的运行中集合，清理日志没有对应删除动作；此变化单列在最终核对中，没有计入本轮清理数量。清理前快照（`.tooling/cleanup-retest-20261116/before.json`）、清理后快照（`.tooling/cleanup-retest-20261116/final.json`）、逐项日志（`.tooling/cleanup-retest-20261116/cleanup-events.jsonl`）、镜像补清记录（`.tooling/cleanup-retest-20261116/image-final-pass.json`）。

## 最终复测

| 检查 | 结果 | 耗时 |
| --- | --- | ---: |
| 直接创建默认 Docker 网络并删除测试网络 | 通过 | 分配记录（`.tooling/cleanup-retest-20261116/network-check.json`） |
| 默认 Compose 网络下的真实容器检查 | 13 项通过 | 14.912 秒 |
| MCP HTTP/stdio 握手 | 通过 | 0.721 秒 |
| MCP 两通道查询链：状态→项目→镜像 | 通过 | 3.192 秒 |
| MCP 两通道各 5 个并发状态查询 | 通过 | 1.780 秒 |
| 小页分页及 Docker 内容 ID 对账 | 通过 | 1.815 秒 |

上述模式耗时含 Dart 进程启动及模式内全部调用，不能当作单个请求耗时。最终各模式退出码与计时（`.tooling/cleanup-retest-20261116/final-retest/retest-results.json`）。

另外独立测量了单次 HTTP 业务请求：

| 请求 | 单次实测 |
| --- | ---: |
| system_status | 183 ms |
| project_list | 553 ms |
| image_list | 235 ms |
| container_list | 102 ms |

这些是当前清理后数据量下的一次测量，不是长期延迟分位数或大规模压力结论。计时日志（`.tooling/cleanup-retest-20261116/final-retest/mcp-latency.log`）。

真实容器复测复用了正在运行任务已经使用的工具链镜像。原 smoke 的临时副本仅将镜像筛选从 golang 改为 本地缓存的业务测试镜像，保留默认 Compose 网络及全部断言；没有沿用初检的 network_mode: none。覆盖配置、启动、inspect、exec 双流及非零退出码、stats、空间查询、运行中保留、停止后计划和仅删除获批资源。测试容器与临时网络已清理。复测脚本（`.tooling/cleanup-retest-20261116/docker_smoke.dart`）、13 项结果（`.tooling/cleanup-retest-20261116/final-retest/docker-default-network.log`）。

## 原分页脚本的对账误报

第一轮清理后复测时，原脚本的分页遍历、顺序、无重复及容器对账均通过，但镜像字符串集合对账报告多出一个 Redis digest 引用。原始结果（`.tooling/cleanup-retest-20261116/mcp-pagination.log`）。

Docker image inspect 证实此引用真实存在，且与 redis:7-alpine 指向同一镜像。该引擎的 RepoTags 包含 digest 形式别名，而 docker image ls 的 repository:tag 行未显示该别名。原脚本把两种显示集合直接要求相等，形成误报；本轮未把原脚本的失败改记为成功。

补充验收按每页 2 条真实遍历：5 个镜像引用共 3 页、7 个容器共 4 页，检查排序、去重、nextOffset、总数和完整性；每个镜像引用均经独立 Docker CLI inspect 解析，最终恰好对应 Docker 的 3 个镜像内容 ID，容器名称集合也一致。验收实现（`.tooling/cleanup-retest-20261116/mcp_reference_check.dart`）、完整结果（`.tooling/cleanup-retest-20261116/final-retest/mcp-canonical-pagination.log`）。

## 版本与范围

本地源码仍是 1.1.2、提交 46280807d06e3608c932ef127c028c889782930c；真实 MCP 仍来自已安装 1.1.1。此次复测针对前次的环境积累和运行查询问题，不替代统一版本后的完整产品验收。此前的 Flutter 检查入口、帮助断言和 DMG 打包问题未在此次修复；同一源码的 437 项自动测试已有本会话先前通过记录，无业务代码修改，因此本轮未重复执行该套测试。

[首次检查报告](runtime-2026-11-16.md) 保留清理前的失败与版本边界。
